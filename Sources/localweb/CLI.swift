import Darwin
import Foundation
import LocalWebCore

private func cliText(_ key: String, _ arguments: String...) -> String {
    Localization.text("cli." + key, arguments: arguments)
}

private struct UsageError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

private struct RedmineUnregistrationFailure: LocalizedError {
    let errorDescription: String?
}

private struct RedmineImportFailure: LocalizedError {
    let errorDescription: String?
}

private struct Options {
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ words: ArraySlice<String>, values keys: Set<String> = [], flags allowed: Set<String> = [],
         reportOption: Bool = true) throws {
        var args = Array(words)
        while !args.isEmpty {
            let option = args.removeFirst()
            if allowed.contains(option), flags.insert(option).inserted { continue }
            guard keys.contains(option), values[option] == nil,
                  let value = args.first, !value.hasPrefix("--"), !value.isEmpty else {
                throw UsageError(cliText("invalid-option") + (reportOption ? ": \(option)" : ""))
            }
            values[option] = args.removeFirst()
        }
    }

    func require(_ key: String) throws -> String {
        guard let value = values[key] else { throw UsageError(cliText("required-option", key)) }
        return value
    }
}

@main
struct CLI {
    static func main() async {
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            var arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == "--home" { arguments = Array(arguments.dropFirst(2)) }
            if arguments.first == "site-backup", arguments.contains("--json"),
               let json = try? JSONEncoder().encode(["error": error.localizedDescription]) {
                FileHandle.standardError.write(json + Data([10]))
            } else {
                FileHandle.standardError.write(Data(("localredmine: \(error.localizedDescription)\n").utf8))
            }
            exit(error is UsageError ? 2 : 1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        var args = arguments
        var home: String?
        if args.first == "--home" {
            guard args.count > 1, !args[1].isEmpty, !args[1].hasPrefix("--") else {
                throw UsageError(cliText("home-required"))
            }
            home = args[1]
            args.removeFirst(2)
        }
        guard let name = args.first else { print(help); return }
        let rest = args.dropFirst()
        switch name {
        case "--version":
            _ = try Options(rest)
            print("localredmine \(LocalStack.version)")
            return
        case "--help", "help":
            _ = try Options(rest)
            print(help)
            return
        default:
            break
        }

        let environment = LocalEnvironmentPreferences().resolve(explicitHome: home.map(fileURL))
        if let warning = environment.warning {
            FileHandle.standardError.write(Data(("localredmine: \(warning)\n").utf8))
        }
        let stack = LocalStack(home: environment.current, redmineOnly: true)
        switch name {
        case "init":
            let options = try Options(rest, values: ["--shared-root"])
            try stack.initialize(sharedRoot: fileURL(options.require("--shared-root")))
        case "doctor":
            _ = try Options(rest)
            try stack.validateProductHome(allowingEmpty: true)
            print(stack.diagnosticReport().joined(separator: "\n"))
        case "site-backup":
            try fullBackup(rest, stack: stack)
        case "backup":
            print(String(decoding: try backupSchedule(rest, stack: stack), as: UTF8.self))
        case "db-admin":
            try databaseAdmin(rest, stack: stack)
        case "redmine":
            try redmine(rest, stack: stack)
        case "site":
            try site(rest, stack: stack)
        case "status" where !rest.contains("--site"):
            _ = try Options(rest, flags: ["--json"])
            try printStatusSummary(stack)
        case "status", "logs":
            try redmine(([name] + rest)[...], stack: stack)
        case "start", "stop", "save", "restore", "sync", "ports", "htdocs", "php", "migrate":
            throw UsageError(cliText("redmine-only.command", name))
        default:
            throw UsageError(cliText("unknown-command", name))
        }
    }

    static func backupSchedule(_ args: ArraySlice<String>, stack: LocalStack) throws -> Data {
        let usage = cliText("backup-schedule-usage")
        guard args.first == "schedule" else { throw UsageError(usage) }
        let words = args.dropFirst()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let schedule: RedmineBackupSchedule
        switch words.first {
        case nil:
            schedule = try stack.redmineBackupSchedule()
        case "show":
            let options = try Options(words.dropFirst(), values: ["--site"], reportOption: false)
            if let site = options.values["--site"] {
                return try encoder.encode(["keep": stack.redmineBackupKeep(id: site)])
            }
            schedule = try stack.redmineBackupSchedule()
        case "set":
            let options = try Options(words.dropFirst(), values: ["--enabled", "--interval-seconds", "--keep", "--site", "--at", "--days"], reportOption: false)
            guard !options.values.isEmpty else { throw UsageError(usage) }
            if let site = options.values["--site"] {
                guard options.values.count == 2, let value = options.values["--keep"], let keep = Int(value) else {
                    throw UsageError(usage)
                }
                try stack.setRedmineBackupKeep(keep, id: site)
                return try encoder.encode(["keep": keep])
            }
            let time = options.values["--at"]
            let days = options.values["--days"]
            guard days == nil || time != nil, time == nil || options.values["--interval-seconds"] == nil else {
                throw UsageError(usage)
            }
            let rule = try time.map { time in
                var weekdays = RedmineCalendarRule.daily
                if let days, days != "daily" {
                    weekdays = try days.components(separatedBy: ",").map { name in
                        guard let index = RedmineCalendarRule.days.firstIndex(of: name) else { throw UsageError(usage) }
                        return index + 1
                    }
                }
                do { return try RedmineCalendarRule(time: time, weekdays: weekdays) }
                catch { throw UsageError(error.localizedDescription + " " + usage) }
            }
            schedule = try stack.updateRedmineBackupSchedule {
                if let rule { $0.calendar = rule }
                if let value = options.values["--enabled"] {
                    guard let enabled = Bool(value) else { throw UsageError(usage) }
                    $0.enabled = enabled
                }
                if let value = options.values["--interval-seconds"] {
                    guard let seconds = Int(value) else { throw UsageError(usage) }
                    $0.calendar = nil
                    $0.intervalSeconds = seconds
                }
                if let value = options.values["--keep"] {
                    guard let keep = Int(value) else { throw UsageError(usage) }
                    $0.keep = keep
                }
            }
        default:
            throw UsageError(usage)
        }
        struct Output: Encodable {
            let enabled: Bool
            let intervalSeconds: Int
            let keep: Int
            let mode: String?
            let time: String?
            let weekdays: [String]?
            let next: String?
        }
        let rule = schedule.calendar
        return try encoder.encode(Output(enabled: schedule.enabled, intervalSeconds: schedule.intervalSeconds,
            keep: schedule.keep, mode: rule == nil ? nil : "calendar", time: rule?.time,
            weekdays: rule?.weekdays.map { RedmineCalendarRule.days[$0 - 1] },
            next: schedule.enabled ? rule?.nextLabel(after: Date(), zone: .current, language: "en_US_POSIX") : nil))
    }

    private static func fullBackup(_ rest: ArraySlice<String>, stack: LocalStack) throws {
        guard let action = rest.first else { throw UsageError(cliText("backup-usage")) }
        var values: Set<String> = ["--vault"]
        var flags: Set<String> = ["--json", "--allow-shared-vault"]
        switch action {
        case "list", "create": values.insert("--site")
        case "verify", "pin", "unpin", "delete", "freeze", "unfreeze": values.insert("--generation")
        case "export": values.formUnion(["--generation", "--output"])
        case "import":
            values = ["--from", "--site", "--path", "--schema", "--gem-cache"]
            flags = ["--json", "--dry-run", "--confirm", "--allow-gem-download", "--trust-site-code"]
        case "restore":
            values.formUnion(["--generation", "--site", "--gem-cache"])
            flags.formUnion(["--resume", "--rollback", "--confirm-shared-files", "--allow-gem-download"])
        default: throw UsageError(cliText("backup-usage"))
        }
        let options = try Options(rest.dropFirst(), values: values, flags: flags, reportOption: false)
        func url(_ key: String) -> URL? {
            options.values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        }
        let generation = options.values["--generation"].flatMap(UUID.init(uuidString:))
        guard generation != nil || options.values["--generation"] == nil,
              !options.flags.isSuperset(of: ["--resume", "--rollback"]),
              !options.flags.isSuperset(of: ["--confirm", "--dry-run"]) else { throw UsageError(cliText("backup-usage")) }
        let recovery = options.flags.contains("--resume") ? "resume" : options.flags.contains("--rollback") ? "rollback" : nil
        if ["restore", "create"].contains(action) { _ = try options.require("--site") }
        if action == "restore", (generation != nil) == (recovery != nil) { throw UsageError(cliText("backup-usage")) }
        if action == "import" { _ = try options.require("--from") }
        let result = try stack.siteBackup(action: action, site: options.values["--site"], generation: generation,
            vault: url("--vault"), allowSharedVault: options.flags.contains("--allow-shared-vault"),
            file: url("--from") ?? url("--output"), path: options.values["--path"], schema: options.values["--schema"],
            confirm: options.flags.contains("--confirm"), confirmSharedFiles: options.flags.contains("--confirm-shared-files"),
            recovery: recovery, executable: Bundle.main.executableURL, gemCache: url("--gem-cache"),
            allowGemDownload: options.flags.contains("--allow-gem-download"), trustSiteCode: options.flags.contains("--trust-site-code"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = options.flags.contains("--json") ? [.sortedKeys] : [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(result), as: UTF8.self))
    }

    private static func printStatusSummary(_ stack: LocalStack) throws {
        struct Summary: Encodable {
            struct Site: Encodable { let id: String; let name: String }
            let sites: [Site]
            let redmineImports: [RedmineImportProgress]
            let redmineUnregistrations: [String: RedmineUnregistrationStatus]
        }
        let sites = try stack.redmineSiteNames().map { Summary.Site(id: $0.id, name: $0.name) }
        let unregistrations = try sites.compactMap { site in
            try stack.redmineUnregistrationStatus(id: site.id).map { (site.id, $0) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let summary = Summary(sites: sites, redmineImports: stack.redmineImportDisplayRecords(),
                              redmineUnregistrations: Dictionary(uniqueKeysWithValues: unregistrations))
        print(String(decoding: try encoder.encode(summary), as: UTF8.self))
    }

    private static func site(_ args: ArraySlice<String>, stack: LocalStack) throws {
        switch args.first {
        case "create":
            let options = try Options(args.dropFirst(), values: ["--id", "--kind", "--name"])
            guard try options.require("--kind") == SiteKind.redmine.rawValue else {
                throw UsageError(cliText("redmine-only.kind"))
            }
            let id = try options.require("--id")
            try stack.createSite(id: id, kind: .redmine, name: options.values["--name"])
            print(cliText("site-created", id))
        case "list":
            _ = try Options(args.dropFirst())
            for site in try stack.redmineSiteNames() { print("\(site.id)\t\(site.name)") }
        case "remove":
            let options = try Options(args.dropFirst(), values: ["--id"], flags: ["--cancel"])
            let id = try options.require("--id")
            if !options.flags.contains("--cancel"), try stack.removeRedmineTrial(id: id) {
                print(cliText("redmine.trial.removed", id))
                return
            }
            let command = ["unregister", "--site", id] + (options.flags.contains("--cancel") ? ["--cancel"] : [])
            try redmine(command[...], stack: stack)
        default:
            throw UsageError(cliText("redmine-only.site"))
        }
    }

    private static func databaseAdmin(_ rest: ArraySlice<String>, stack: LocalStack) throws {
        guard let action = rest.first else { throw UsageError(cliText("db-admin.usage")) }
        let words = rest.dropFirst()
        func options(_ keys: Set<String> = [], _ flags: Set<String> = []) throws -> Options {
            try Options(words, values: keys, flags: flags, reportOption: false)
        }
        func target(_ options: Options) throws -> String {
            let id = try options.require("--target")
            guard id.hasPrefix("redmine:"), id.count > "redmine:".count else {
                throw UsageError(cliText("redmine-only.target"))
            }
            return id
        }
        func printInfo(_ info: DatabaseAdminConnection) {
            print("\(info.target.id) (\(info.target.name))")
            print(info.socket.path)
            print(cliText("db-admin.accounts", info.username))
            print((info.accountState ?? (info.configured ? .verified : .unverified)).label)
            print(info.instructions)
        }
        switch action {
        case "db-start", "db-stop":
            let target = try target(options(["--target"]))
            if action == "db-start" { try stack.startDatabaseService(target: target) }
            else { try stack.stopDatabaseService(target: target) }
        case "db-status":
            let args = try options(["--target"], ["--json", "--observe"])
            if args.flags.contains("--observe") {
                do {
                    let status = try stack.observeDatabaseAdmin(target: target(args))
                    if args.flags.contains("--json") {
                        print(String(decoding: try JSONEncoder().encode(status), as: UTF8.self))
                    } else {
                        print(status.permissions?.state.rawValue ?? "unverified")
                        if let permissions = status.permissions {
                            print("users\t" + permissions.users.joined(separator: ", "))
                            if let scope = permissions.scope { print("scope\t" + scope.rawValue) }
                            if let reason = permissions.reason { print(reason) }
                            for (action, reason) in [("db-start", permissions.startBlock), ("db-stop", permissions.stopBlock),
                                                     ("open", status.phpMyAdminBlock), ("stop", status.closePHPMyAdminBlock)] {
                                print("\(action)\t\(reason ?? cliText("available"))")
                            }
                        }
                        print("phpMyAdmin\t" + (status.instanceUnverifiedReason ?? (status.instanceRunning ? "running" : "stopped")))
                    }
                } catch is DatabaseObservationBusy {
                    print(args.flags.contains("--json") ? #"{"state":"busy"}"# : "busy")
                }
                return
            }
            let permissions = try stack.databaseServiceStatus(target: target(args))
            if args.flags.contains("--json") { print(String(decoding: try JSONEncoder().encode(permissions), as: UTF8.self)) }
            else {
                print(permissions.state.rawValue)
                if let scope = permissions.scope { print("scope\t" + scope.rawValue) }
                if !permissions.users.isEmpty {
                    print(Localization.text("dbAdmin.users", arguments: [permissions.users.joined(separator: ", ")]))
                }
                for (operation, block) in [("connect", permissions.connectionBlock), ("db-start", permissions.startBlock),
                                           ("db-stop", permissions.stopBlock)] {
                    print("\(operation)\t\(block ?? cliText("available"))")
                }
            }
        case "status":
            let args = try options(["--target"], ["--json"])
            let status = try stack.databaseAdminStatus(target: target(args))
            if args.flags.contains("--json") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(status), as: UTF8.self))
                return
            }
            printInfo(status.connection)
            if let detail = status.permissions?.reason { print(detail) }
            for user in status.permissions?.users ?? [] { print(user) }
            if status.blocked != .databaseUnresponsive {
                print(cliText(status.databaseRunning ? "db-admin.running" : "db-admin.stopped"))
            }
            print("phpMyAdmin: " + (status.phpMyAdminVersion ?? cliText(status.phpMyAdminInstalled ? "db-admin.unknown" : "db-admin.missing")))
            print(cliText("db-admin.selected-php", status.selectedPHP ?? "—"))
            for php in status.phpOptions {
                print([php.series, php.version, php.compatibility.label].joined(separator: "\t"))
                for reason in php.reasons { print(reason) }
                if let error = php.lastError { print(error) }
            }
            print(cliText("db-admin.instance", status.instanceTarget ?? "—",
                          cliText(status.instanceRunning ? "db-admin.running" : "db-admin.stopped")))
            if let url = status.instanceURL { print(url.absoluteString) }
            if let blocked = status.blocked { print(blocked.reason, blocked.nextAction) }
        case "info":
            try printInfo(stack.databaseAdminInfo(target: target(options(["--target"]))))
        case "set-password":
            let args = try options(["--target"], ["--password-stdin"])
            let id = try target(args)
            let password: String
            if args.flags.contains("--password-stdin") {
                guard let line = readLine() else { throw UsageError(cliText("db-admin.input-failed")) }
                password = line
            } else {
                func prompt(_ key: String) throws -> String {
                    var buffer = [CChar](repeating: 0, count: 8192)
                    defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress!, $0.count, 0, $0.count) } }
                    guard readpassphrase(cliText(key), &buffer, buffer.count, RPP_REQUIRE_TTY) != nil,
                          let value = buffer.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }) else { throw UsageError(cliText("db-admin.input-failed")) }
                    return value
                }
                password = try prompt("db-admin.prompt")
                guard try prompt("db-admin.confirm").utf8.elementsEqual(password.utf8) else {
                    throw UsageError(cliText("db-admin.mismatch"))
                }
            }
            try stack.setDatabaseAdminPassword(target: id, password: password)
        case "php":
            try stack.setDatabaseAdminPHP(series: options(["--series"]).require("--series"))
        case "open":
            print(try stack.openDatabaseAdmin(target: target(options(["--target"]))).absoluteString)
        case "stop":
            _ = try options()
            try stack.stopDatabaseAdmin()
        default:
            throw UsageError(cliText("db-admin.usage"))
        }
    }

    static func verifyGeneration(_ words: ArraySlice<String>, stack: LocalStack,
                                 cancellation: RedmineImportCancellation) throws -> (RedmineGenerationVerification, Bool) {
        let options = try Options(words, values: ["--site", "--generation", "--source"], flags: ["--json"], reportOption: false)
        let site = try options.require("--site")
        guard site.range(of: #"^[a-z][a-z0-9_-]{0,31}\z"#, options: .regularExpression) != nil,
              let generation = UUID(uuidString: try options.require("--generation")),
              let source = RedmineGenerationSource(rawValue: try options.require("--source")) else {
            throw UsageError(cliText("redmine.verify-usage"))
        }
        return (stack.verifyRedmineGeneration(id: site, generation: generation, source: source,
                                              cancellation: cancellation), options.flags.contains("--json"))
    }

    private static func redmine(_ args: ArraySlice<String>, stack: LocalStack) throws {
        let usage = cliText("redmine.usage")
        guard let action = args.first else { throw UsageError(usage) }
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let words = args.dropFirst()
        switch action {
        case "verify-generation":
            let (report, json) = try verifyGeneration(words, stack: stack, cancellation: .init(handleSignals: true))
            if json {
                print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
            } else {
                print(report.summary)
            }
            if report.code != .passed { exit(1) }
        case "scope-protocol":
            guard words.isEmpty else { throw UsageError(usage) }
            print("2")
        case "import-generation":
            let options = try Options(words, values: ["--site", "--name", "--from", "--archive", "--gem-cache", "--cipher-key-file"],
                                      flags: ["--check-only", "--without-cipher-key"], reportOption: false)
            let site = try stack.importRedmineGeneration(from: fileURL(options.require("--from")), id: options.values["--site"],
                name: options.values["--name"], cipherKey: options.values["--cipher-key-file"].map(fileURL),
                withoutCipherKey: options.flags.contains("--without-cipher-key"),
                checkOnly: options.flags.contains("--check-only"), archive: options.values["--archive"].map(fileURL),
                gemCache: options.values["--gem-cache"].map(fileURL), warning: {
                    FileHandle.standardError.write(Data(($0 + "\n").utf8))
                })
            print(site)
        case "import":
            let options = try Options(words, values: ["--site", "--name", "--from", "--archive", "--gem-cache"],
                                      flags: ["--check-only", "--retry", "--discard"], reportOption: false)
            let id: String
            if let selected = options.values["--site"] { id = selected }
            else if let source = options.values["--from"] { id = try stack.suggestedRedmineImportID(from: fileURL(source), generation: false) }
            else { throw UsageError(cliText("redmine.import-usage")) }
            let special = options.flags
            guard special.count <= 1 else { throw UsageError(cliText("redmine.import-usage")) }
            if special.contains("--discard") {
                guard options.values.count == 1 else { throw UsageError(cliText("redmine.import-usage")) }
                try stack.discardRedmineImport(id: id)
                return
            }
            let report: RedmineImportReport
            if special.contains("--check-only") {
                report = try stack.checkRedmineImport(from: fileURL(options.require("--from")), id: id,
                                                      name: options.values["--name"])
            } else {
                let retry = special.contains("--retry")
                guard !retry || (options.values["--from"] == nil && options.values["--name"] == nil) else {
                    throw UsageError(cliText("redmine.import-usage"))
                }
                let path = retry ? nil : try fileURL(options.require("--from"))
                report = try stack.importRedmine(from: path, id: id, name: options.values["--name"], retry: retry,
                    archive: options.values["--archive"].map(fileURL), gemCache: options.values["--gem-cache"].map(fileURL),
                    cancellation: .init(handleSignals: true)) { value in
                        let label = (value.current ?? value.completed).label
                        FileHandle.standardError.write(Data((label + "\n").utf8))
                    }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
            if !report.passed { throw RedmineImportFailure(errorDescription: cliText("redmine.import-check-failed")) }
        case "check-updates":
            let options = try Options(words, values: ["--site"])
            let result = try stack.checkRedmineUpdates(id: options.require("--site"))
            for message in result.messages { print(message) }
        case "trial-backups", "try-update":
            var keys: Set<String> = action == "trial-backups" ? ["--site"]
                : ["--site", "--generation", "--version", "--archive", "--gem-cache", "--cipher-key-file"]
            #if DEBUG
            if action == "try-update" { keys.insert("--trial-fixture") }
            #endif
            let options = try Options(words, values: keys)
            let id = try options.require("--site")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            if action == "trial-backups" {
                let selection = try stack.redmineTrialSelection(id: id)
                print(String(decoding: try encoder.encode(selection), as: UTF8.self))
                return
            }
            guard let generation = UUID(uuidString: try options.require("--generation")) else {
                throw UsageError(cliText("redmine.invalid-generation"))
            }
            func runTrial() throws -> RedmineTrial {
                try stack.tryRedmineUpdate(id: id, generation: generation, candidateVersion: options.values["--version"],
                    executable: executable, archive: options.values["--archive"].map(fileURL),
                    gemCache: options.values["--gem-cache"].map(fileURL), cipherKey: options.values["--cipher-key-file"].map(fileURL)) {
                        let date = ISO8601DateFormatter().string(from: $0.backupCreatedAt)
                        let label = cliText("redmine.trial.progress", $0.site, date, $0.stage.label)
                        let details = $0.excludedThemes.isEmpty ? [] : [cliText("redmine.trial.themes", $0.excludedThemes.joined(separator: ", "))]
                        FileHandle.standardError.write(Data((([label] + details).joined(separator: "\n") + "\n").utf8))
                    }
            }
            let result: RedmineTrial
            #if DEBUG
            if let folder = options.values["--trial-fixture"] {
                result = try stack.withRedmineTrialFixture(fileURL(folder), run: runTrial)
            } else {
                result = try runTrial()
            }
            #else
            result = try runTrial()
            #endif
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        case "install":
            var keys: Set<String> = ["--site", "--locale", "--archive", "--gem-cache", "--puma-port", "--web-port", "--db-admin-port"]
            #if DEBUG
            keys.insert("--trial-fixture")
            #endif
            let options = try Options(words, values: keys)
            let chosen: RedminePorts?
            let legacy = try options.values["--db-admin-port"].map(redminePort) ?? 0
            if options.values["--puma-port"] != nil || options.values["--web-port"] != nil || legacy != 0 {
                chosen = try RedminePorts(puma: redminePort(options.require("--puma-port")),
                                          web: redminePort(options.require("--web-port")), databaseAdmin: legacy)
            } else { chosen = nil }
            func install() throws {
                try stack.installRedmine(id: options.require("--site"), locale: options.values["--locale"], ports: chosen,
                                         archive: options.values["--archive"].map(fileURL), gemCache: options.values["--gem-cache"].map(fileURL)) {
                    FileHandle.standardError.write(Data(($0 + "\n").utf8))
                }
            }
            #if DEBUG
            if let folder = options.values["--trial-fixture"] {
                try stack.withRedmineTrialFixture(fileURL(folder), run: install)
                return
            }
            #endif
            try install()
        case "save", "publish", "restore", "recover":
            let flags: Set<String> = switch action {
            case "restore": ["--site", "--generation", "--archive", "--gem-cache", "--cipher-key-file"]
            case "publish": ["--site", "--generation"]
            default: ["--site"]
            }
            let options = try Options(words, values: flags, flags: action == "restore" ? ["--without-cipher-key"] : [],
                                      reportOption: false)
            let id = try options.require("--site")
            let generation = try options.values["--generation"].map { value in
                guard let id = UUID(uuidString: value) else { throw UsageError(cliText("redmine.invalid-generation")) }
                return id
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            switch action {
            case "save":
                print(String(decoding: try encoder.encode(stack.saveRedmine(id: id)), as: UTF8.self))
            case "publish":
                print(String(decoding: try encoder.encode(stack.publishRedmine(id: id, generation: generation)), as: UTF8.self))
            case "restore":
                guard let generation else { throw UsageError(cliText("redmine.generation-required")) }
                let result = try stack.restoreRedmine(id: id, generation: generation, executable: executable,
                                                      archive: options.values["--archive"].map(fileURL),
                                                      gemCache: options.values["--gem-cache"].map(fileURL),
                                                      cipherKey: options.values["--cipher-key-file"].map(fileURL),
                                                      withoutCipherKey: options.flags.contains("--without-cipher-key")) {
                    FileHandle.standardError.write(Data(($0 + "\n").utf8))
                }
                print(String(decoding: try encoder.encode(result), as: UTF8.self))
            default:
                try stack.recoverRedmineRestore(id: id, executable: executable) {
                    FileHandle.standardError.write(Data(($0 + "\n").utf8))
                }
            }
        case "lan":
            if Array(words) == ["--help"] { print(cliText("redmine.lan-options")); return }
            let options = try Options(words, values: ["--site", "--address", "--port", "--allow", "--interface"],
                                      flags: ["--off", "--auto", "--enable"], reportOption: false)
            let id = try options.require("--site")
            let auto = options.flags.contains("--auto")
            let off = options.flags.contains("--off")
            let enable = options.flags.contains("--enable")
            let manual = ["--address", "--port", "--allow"].contains { options.values[$0] != nil }
            guard !(off && enable), !(auto && manual), auto || options.values["--interface"] == nil,
                  auto || off || enable || manual else { throw UsageError(cliText("redmine.lan-options")) }
            let deferred = try stack.configureRedmineLAN(id: id) { settings in
                if auto {
                    settings.mode = .automatic
                    if let name = options.values["--interface"] {
                        settings.interface = name == "default" ? nil : name
                    }
                }
                if manual {
                    settings.mode = .manual
                    settings.manual = try RedmineLAN(address: options.require("--address"),
                                                     port: redminePort(options.require("--port")),
                                                     allowed: options.require("--allow").components(separatedBy: ","))
                }
                if off { settings.enabled = false }
                else if enable || manual { settings.enabled = true }
            }
            print(cliText(deferred ? "redmine.lan-saved-next" : "redmine.lan-saved"))
        case "lan-candidates":
            if Array(words) == ["--help"] { print("redmine lan-candidates --site <id> [--json]"); return }
            let options = try Options(words, values: ["--site"], flags: ["--json"], reportOption: false)
            let network = try stack.redmineLANCandidates(id: options.require("--site"))
            if options.flags.contains("--json") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(network), as: UTF8.self))
            } else {
                for candidate in network.candidates {
                    print([candidate.label, candidate.address, candidate.cidr, candidate.reason].compactMap { $0 }.joined(separator: "  "))
                }
                if let reason = network.selectionIssue { print(reason) }
            }
        case "daemon-plan":
            let options = try Options(words, values: ["--site", "--output", "--executable"])
            let output = fileURL(try options.require("--output"))
            let binary = options.values["--executable"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? executable
            let plan = try stack.redmineDaemonPlan(id: options.require("--site"), executable: binary, plistSource: output)
            try plan.plist.write(to: output, options: .withoutOverwriting)
            print(plan.commands.joined(separator: "\n"))
        case "db-admin":
            throw UsageError(cliText("db-admin.usage"))
        case "logs":
            let options = try Options(words, values: ["--site", "--service"])
            let id = try options.require("--site")
            let services: [RedmineLogService]
            if let name = options.values["--service"] {
                if name == "php-fpm" { throw UsageError(cliText("redmine.retired-fpm-log")) }
                guard let service = RedmineLogService(rawValue: name) else {
                    throw UsageError(cliText("redmine.invalid-service"))
                }
                services = [service]
            } else {
                services = RedmineLogService.allCases
            }
            for service in services {
                if services.count > 1 { print("[\(service.rawValue)]") }
                print(try stack.redmineLogs(id: id, service: service))
            }
        case "supervise":
            let options = try Options(words, values: ["--site", "--mode"])
            try stack.superviseRedmine(id: options.require("--site"), mode: options.require("--mode"))
        case "unregister":
            let options = try Options(words, values: ["--site"], flags: ["--cancel"])
            let id = try options.require("--site")
            if options.flags.contains("--cancel") {
                try stack.cancelRedmineUnregistration(id: id)
                print(cliText("redmine.unregister-cancelled"))
            } else {
                let result: RedmineUnregistrationStatus
                do { result = try stack.unregisterRedmine(id: id) }
                catch {
                    if let state = try? stack.redmineUnregistrationStatus(id: id), state.stage != .unregistered {
                        let guidance = cliText("redmine.unregister-retry", id)
                        throw RedmineUnregistrationFailure(errorDescription: error.localizedDescription + "\n" + guidance)
                    }
                    throw error
                }
                if result.waitingForDaemon {
                    print(cliText("redmine.unregister-daemon-wait"))
                    print(result.daemonRemovalCommands.joined(separator: "\n"))
                } else {
                    print(cliText("redmine.unregistered"))
                }
            }
        case "reattach":
            let options = try Options(words, values: ["--site"])
            try stack.reattachRedmine(id: options.require("--site"))
            print(cliText("redmine.reattached"))
        case "start", "stop", "restart", "status", "agent-register", "agent-unregister":
            let options = try Options(words, values: ["--site"], flags: ["status", "stop"].contains(action) ? ["--json"] : [])
            let id = try options.require("--site")
            switch action {
            case "start": try stack.startRedmine(id: id, executable: executable)
            case "stop":
                let stopped = try stack.stopRedmine(id: id)
                let reason = stopped.reason
                if options.flags.contains("--json") {
                    var result = ["scope": stopped.scope]
                    result["reason"] = reason
                    print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
                } else if let reason { print(reason) }
            case "restart": try stack.restartRedmine(id: id, executable: executable)
            case "status":
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .iso8601
                print(String(decoding: try encoder.encode(stack.redmineStatus(id: id)), as: UTF8.self))
            case "agent-register": try stack.registerRedmineAgent(id: id, executable: executable)
            default: try stack.unregisterRedmineAgent(id: id)
            }
        default:
            throw UsageError(usage)
        }
    }

    private static func redminePort(_ value: String) throws -> UInt16 {
        guard let port = UInt16(value), String(port) == value else { throw UsageError(cliText("redmine.invalid-port")) }
        return port
    }

    static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    static var help: String {
        """
        localredmine [--home <dir>] <command>
            \(cliText("help.home-precedence"))
          --help | help
          --version
          doctor
          init --shared-root <dir>
            \(cliText("help.shared-root"))
          site create --id <id> --kind redmine [--name <\(cliText("help.display-name"))>]
          site list
          site remove --id <id> [--cancel]
            \(cliText("redmine-only.remove"))
          \(cliText("backup-usage"))
          redmine import-generation --from <UUID.redmine.tar.gz|UUID.json> [--site <id>] [--name <label>] [--cipher-key-file <file> | --without-cipher-key] [--check-only]
          redmine import --from <folder> [--site <id>] [--name <label>] [--check-only]
          redmine import --site <id> (--retry | --discard)
          db-admin status --target redmine:<id> [--json]
          db-admin db-status [--observe] [--json] --target redmine:<id>
          db-admin db-start|db-stop --target redmine:<id>
            \(cliText("help.db-service"))
          db-admin php --series <series>
          db-admin open --target redmine:<id>
          db-admin stop
          db-admin info --target redmine:<id>
          db-admin set-password --target redmine:<id> [--password-stdin]
          redmine install --site <id> [--locale ja] [--puma-port <port> --web-port <port>]
              [--archive <tar.gz>] [--gem-cache <directory>]
          redmine check-updates --site <id>
          redmine trial-backups --site <id>
          redmine try-update --site <id> --generation <uuid> [--version <version>] [--cipher-key-file <path>]
              [--archive <tar.gz>] [--gem-cache <directory>]
          redmine <start|restart|agent-register|agent-unregister> --site <id>
          redmine <stop|status> --site <id> [--json]
            \(cliText("help.status"))
          redmine save --site <id>
            \(cliText("help.save"))
          backup schedule show [--site <id>]
          backup schedule set [--enabled true|false] [--interval-seconds <seconds> | --at HH:mm [--days daily|mon,tue,...]] [--keep <count>]
          backup schedule set --site <id> --keep <count>
            \(cliText("help.backup-schedule"))
          redmine publish --site <id> [--generation <uuid>]
          redmine verify-generation --site <id> --generation <uuid> --source pending|retained|shared|legacy [--json]
            \(cliText("help.verify-generation"))
          redmine restore --site <id> --generation <uuid> [--archive <file>] [--gem-cache <folder>] [--cipher-key-file <file> | --without-cipher-key]
            \(cliText("help.restore"))
          redmine recover --site <id>
            \(cliText("help.recover"))
          redmine lan --site <id> [--auto [--interface <name|default>] | --address <ip> --port <port> --allow <ip-or-cidr,...>]
              [--enable | --off]
          redmine lan-candidates --site <id> [--json]
            \(cliText("redmine.lan-help"))
          redmine daemon-plan --site <id> --output <file> [--executable <path>]
          redmine logs --site <id> [--service <supervisor|mariadb|puma|httpd>]
          status [--site <id>] [--json]
          logs --site <id> [--service <supervisor|mariadb|puma|httpd>]

        \(cliText("help.minimum-version"))
        \(cliText("help.output-language"))
        """
    }
}
