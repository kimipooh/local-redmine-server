import Foundation

public struct RedmineImportAssessment: Codable {
    public enum Classification: String, Codable { case standard, requiresTrust, unavailable }

    public let classification: Classification
    public let summary: String
    public let reasons: [String]
    public let managedSettings: [String]
    public let requiredFlags: [String]

    func requireAdmission(trustingCode: Bool) throws {
        guard classification == .standard || (classification == .requiresTrust && trustingCode) else {
            throw LocalWebError(([summary] + reasons).joined(separator: "\n"))
        }
    }

    static func settingsNotes(_ paths: [String], placed: Bool) -> [String] {
        paths.map { coreText(placed ? "siteBackup.setting-placed" : "siteBackup.setting-differs", $0) }
    }
}

enum RedmineBackupCode {
    struct Reference: Codable {
        let distribution: RedmineDistribution
        let hashes: [String: String]
        let gemNames: Set<String>

        static var legacy: Self {
            .init(distribution: .legacy, hashes: RedmineRelease.backupFileHashes, gemNames: RedmineRelease.standardGemNames)
        }

        static func shippedFiles(_ app: URL) throws -> [String: String] {
            let inventory = try SiteBackupArchive.inventory(app, named: "app", recordLinks: true, excluding: FullRedmineMetadata.excludes)
            return Dictionary(uniqueKeysWithValues: inventory.filter { $0.kind == .file }.map {
                (String($0.path.dropFirst("app/".count)), $0.sha256)
            })
        }

        init(distribution: RedmineDistribution, hashes: [String: String], gemNames: Set<String>) {
            self.distribution = distribution
            self.hashes = hashes
            self.gemNames = gemNames
        }

        init(distribution: RedmineDistribution, hashes: [String: String], standardApp: URL) throws {
            let lock = try reader(at: standardApp)("Gemfile.lock", 2_097_152)
            let inspected = inspectLock(lock)
            guard inspected.reasons.isEmpty else { throw backupError("redmine-gems") }
            self.init(distribution: distribution, hashes: hashes, gemNames: inspected.gems)
        }

        static func file(in gems: URL) -> URL { gems.appending(path: ".localredmine-distribution.json") }

        static func read(_ release: RedmineDistribution, from gems: URL) throws -> Self {
            if release == .legacy { return .legacy }
            let file = file(in: gems)
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
            let reference = try redmineBackupJSON(Self.self, from: file)
            guard reference.distribution == release else { throw CreationMismatch() }
            return reference
        }
    }

    // The reader sees only verified archive members (or the private capture copy).
    typealias Reader = (_ relativePath: String, _ limit: Int) throws -> Data?

    static func reader(at app: URL) -> Reader {
        { path, limit in
            let file = try SiteBackupArchive.input(app.appending(path: path))
            defer { try? file.close() }
            return try file.read(upToCount: limit + 1) ?? Data()
        }
    }

    static func managedDifferences(_ members: [BackupMember]) -> [String] {
        var differences = Set(RedmineConfiguration.managedRailsSettings.map { "config/" + $0.0 })
        let expected = Dictionary(uniqueKeysWithValues: RedmineConfiguration.managedRailsSettings.map {
            ("site/app/config/" + $0.0, SiteBackupArchive.digest(Data($0.1.utf8)))
        })
        for entry in members where entry.kind == .file && expected[entry.path] == entry.sha256 {
            differences.remove(String(entry.path.dropFirst("site/app/".count)))
        }
        return differences.sorted()
    }

    static func assess(_ members: [BackupMember], read: Reader, using distribution: Reference = .legacy) throws -> RedmineImportAssessment {
        let prefix = "site/app/"
        var hashes = [String: String]()
        for entry in members where entry.kind == .file && entry.path.hasPrefix(prefix) {
            hashes[String(entry.path.dropFirst(prefix.count))] = entry.sha256
        }
        let settings = managedDifferences(members)
        var reference = distribution.hashes
        reference["Gemfile.local"] = SiteBackupArchive.digest(Data("gem 'puma', group: :production\n".utf8))
        let generated = Set(RedmineConfiguration.managedRailsSettings.map { "config/" + $0.0 } + ["Gemfile.lock", "db/schema.rb"])
        var plugins = Set<String>(), themes = Set<String>()
        var added = [String](), changed = [String]()
        let missing = reference.keys.filter { hashes[$0] == nil }
        for (path, hash) in hashes where !generated.contains(path) {
            if let shipped = reference[path] {
                if shipped != hash { changed.append(path) }
                continue
            }
            let parts = path.split(separator: "/")
            if parts.first == "plugins", parts.count >= 2 {
                if try declarativePlugin(path, parts: parts, read: read) { continue }
                plugins.insert(String(parts[1]))
            }
            if parts.first == "themes", parts.count >= 2 {
                if matches(path, #"^themes/[a-zA-Z0-9_-]+/(?:[a-zA-Z0-9._-]+/)*[a-zA-Z0-9_-]+\.(?:css|png|jpe?g|gif|webp|woff2?)\z"#) { continue }
                themes.insert(String(parts[1]))
            }
            added.append(path)
        }

        var reasons = [String]()
        for (key, paths) in [("changed", changed), ("added", added), ("missing", missing)] where !paths.isEmpty {
            reasons.append(coreText("siteBackup.paths-" + key, String(paths.count), paths.sorted().prefix(20).joined(separator: ", ")))
        }
        for plugin in plugins.sorted() { reasons.append(coreText("siteBackup.code-plugin", plugin)) }
        for theme in themes.sorted() { reasons.append(coreText("siteBackup.code-theme", theme)) }
        let lock = try hashes["Gemfile.lock"].flatMap { _ in try read("Gemfile.lock", 2_097_152) }
        let dependencies = inspectLock(lock)
        reasons += dependencies.reasons
        let additional = dependencies.gems.subtracting(distribution.gemNames).sorted()
        if !additional.isEmpty { reasons.append(coreText("siteBackup.code-gems", additional.joined(separator: ", "))) }
        let links = members.filter { $0.kind == .symbolicLink }.map { String($0.path.dropFirst(prefix.count)) }.sorted()
        if !links.isEmpty { reasons.append(coreText("siteBackup.link-dependencies", String(links.count), links.prefix(20).joined(separator: ", "))) }
        let classification: RedmineImportAssessment.Classification
        if !dependencies.reasons.isEmpty || !links.isEmpty || hashes["Gemfile"] == nil {
            classification = .unavailable
        } else {
            classification = reasons.isEmpty ? .standard : .requiresTrust
        }
        let flags = classification == .unavailable ? [] : classification == .standard ? ["--confirm"] : ["--confirm", "--trust-site-code"]
        return RedmineImportAssessment(classification: classification, summary: coreText("siteBackup.import-" + classification.rawValue),
                                       reasons: reasons, managedSettings: settings, requiredFlags: flags)
    }

    private static func declarativePlugin(_ path: String, parts: [Substring], read: Reader) throws -> Bool {
        guard parts.count >= 3, matches(String(parts[1]), #"^[a-z][a-z0-9_]*\z"#) else { return false }
        if parts.count == 5, parts[2] == "db", parts[3] == "migrate",
           matches(String(parts[4]), #"^[0-9]{1,14}_[a-z][a-z0-9_]*\.rb\z"#) { return true }
        guard parts.count == 3, parts[2] == "init.rb", let bytes = try read(path, 16_384), bytes.count <= 16_384,
              let text = String(data: bytes, encoding: .utf8) else { return false }
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.first == "Redmine::Plugin.register :\(parts[1]) do" && lines.last == "end" && lines.count >= 2 &&
            lines.dropFirst().dropLast().allSatisfy { matches($0, #"^(?:name|author|description|version) '[A-Za-z0-9 ._-]+'\z"#) }
    }

    private static func inspectLock(_ bytes: Data?) -> (gems: Set<String>, reasons: [String]) {
        guard let bytes, bytes.count <= 2_097_152, let lock = String(data: bytes, encoding: .utf8) else {
            return ([], [coreText("siteBackup.lock-invalid")])
        }
        var section = "", sources = Set<String>(), gems = Set<String>()
        var canonicalRemote = false, gemSection = false, incompleteSource = false
        for line in lock.components(separatedBy: .newlines) where !line.isEmpty {
            if !line.hasPrefix(" ") {
                if section == "GEM" && !canonicalRemote { incompleteSource = true }
                section = line
                canonicalRemote = false
                if section == "GEM" { gemSection = true }
                else if !["PLATFORMS", "DEPENDENCIES", "RUBY VERSION", "BUNDLED WITH", "CHECKSUMS"].contains(section) {
                    sources.insert(["GIT", "PATH"].contains(section) ? section : coreText("siteBackup.lock-unknown"))
                }
            } else if line.trimmingCharacters(in: .whitespaces).hasPrefix("remote:") {
                guard section == "GEM" else { continue }
                let remote = line.trimmingCharacters(in: .whitespaces).dropFirst("remote:".count)
                    .trimmingCharacters(in: .whitespaces)
                if ["https://rubygems.org", "https://rubygems.org/", "https://rubygems.org:443", "https://rubygems.org:443/"].contains(remote.lowercased()) {
                    canonicalRemote = true
                } else {
                    // Omit credentials, paths, queries and fragments from diagnostics.
                    let host = URLComponents(string: remote)?.host.flatMap { matches($0, #"^[A-Za-z0-9.-]+\z"#) ? $0 : nil }
                    sources.insert(host ?? coreText("siteBackup.lock-unknown"))
                }
            } else if section == "GEM", canonicalRemote, line.hasPrefix("    "), !line.hasPrefix("     "),
                      let name = line.dropFirst(4).split(separator: " ").first, matches(String(name), #"^[A-Za-z0-9_.-]+\z"#) {
                gems.insert(String(name))
            }
        }
        var reasons = sources.sorted().map { coreText("siteBackup.lock-source", $0) }
        if section == "GEM" && !canonicalRemote { incompleteSource = true }
        if !gemSection || incompleteSource || gems.isEmpty { reasons.append(coreText("siteBackup.lock-invalid")) }
        return (gems, reasons)
    }
}
