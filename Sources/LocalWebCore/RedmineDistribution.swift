import Foundation

private struct RedmineVersion: Comparable {
    let components: [Substring]
    var series: String { components.prefix(2).map { $0.isEmpty ? "0" : String($0) }.joined(separator: ".") }

    static func isStable(_ version: String) -> Bool {
        matches(version, #"^[0-9]+\.[0-9]+\.[0-9]+\z"#)
    }

    init(_ version: String) {
        // The caller has already validated the three decimal components.
        components = version.split(separator: ".").map { $0.drop(while: { $0 == "0" }) }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components) { left, right in
            left.count == right.count ? left < right : left.count < right.count
        }
    }
}

public struct RedmineDistribution: Codable, Equatable, Sendable {
    public let version: String
    public let sha256: String

    static let supportedSeries: Set<String> = ["7.0"]
    static let legacy = Self(version: RedmineRelease.version, sha256: RedmineRelease.sha256)
    static let base = URL(string: "https://www.redmine.org/releases/")!
    var archive: String { "redmine-\(version).tar.gz" }
    var archiveURL: URL { Self.base.appending(path: archive) }
    fileprivate var number: RedmineVersion { RedmineVersion(version) }

    func isPatchUpdate(from installed: Self) -> Bool {
        Self.supportedSeries.contains(number.series) && number.series == installed.number.series && number > installed.number
    }

    init?(recordedVersion version: String, sha256: String?) {
        guard RedmineVersion.isStable(version) else { return nil }
        let digest = sha256 ?? (version == Self.legacy.version ? Self.legacy.sha256 : "")
        guard matches(digest, #"^[0-9a-f]{64}\z"#),
              version != Self.legacy.version || digest == Self.legacy.sha256 else { return nil }
        self.init(version: version, sha256: digest)
    }

    private init(version: String, sha256: String) {
        self.version = version
        self.sha256 = sha256
    }

    static func migrationIDs(in app: URL) throws -> Set<UInt64> {
        let directory = app.appending(path: "db/migrate")
        try requireRealDirectory(directory)
        let files = try fs.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".rb") }
        let ids = Set(files.compactMap { $0.split(separator: "_", maxSplits: 1).first.flatMap { UInt64($0) } })
        guard !ids.isEmpty, ids.count == files.count else {
            throw LocalWebError(StoredMessage("redmine.restored-migrations-invalid"))
        }
        return ids
    }

    static func candidates(_ index: String) throws -> [Self] {
        let row = try NSRegularExpression(pattern:
            #"^\|/2\.[ \t]+redmine-([0-9A-Za-z][0-9A-Za-z.+-]*)[ \t]+\|/2\.[ \t]+[0-9]{4}-[0-9]{2}-[0-9]{2}[ \t]+\|[ \t]+\"redmine-\1\.tar\.gz\":/releases/redmine-\1\.tar\.gz[ \t]+\|[ \t]+@([0-9a-fA-F]{64})@[ \t]+\|[ \t]*\z"#)
        var releases: [String: Self] = [:]
        var hasReleaseRow = false
        for line in index.split(whereSeparator: \.isNewline) {
            let string = String(line)
            guard let found = row.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
                  let version = Range(found.range(at: 1), in: string),
                  let hash = Range(found.range(at: 2), in: string) else { continue }
            hasReleaseRow = true
            let number = String(string[version])
            guard RedmineVersion.isStable(number) else { continue }
            let release = Self(version: number, sha256: string[hash].lowercased())
            if let previous = releases[release.version], previous != release {
                throw LocalWebError(StoredMessage("redmine.release-invalid", "released.txt"))
            }
            releases[release.version] = release
        }
        guard hasReleaseRow else { throw LocalWebError(StoredMessage("redmine.release-invalid", "released.txt")) }
        return releases.values.sorted { lhs, rhs in
            lhs.number == rhs.number ? lhs.version > rhs.version : lhs.number > rhs.number
        }
    }
}

public struct RedmineUpdateCheck: Equatable, Sendable {
    public let installedVersion: String
    public let candidate: RedmineDistribution?
    public let newerSeries: [String]

    public var messages: [String] {
        var lines = [coreText("redmine.update-current", installedVersion)]
        if let candidate {
            lines.append(coreText("redmine.update-candidate", candidate.version))
        } else {
            lines.append(coreText("redmine.update-none", RedmineVersion(installedVersion).series))
        }
        if !newerSeries.isEmpty { lines.append(Self.newerSeriesNotice(newerSeries)) }
        return lines
    }

    static func newerSeriesNotice(_ series: [String]) -> String {
        coreText("redmine.release-newer-series", series.joined(separator: ", "))
    }
}

struct RedmineReleaseSource: Sendable {
    typealias Fetch = @Sendable (URL, URL, UInt64, Double, () -> Bool) throws -> Void
    @TaskLocal static var current = live
    let fetch: Fetch

    static let live = Self { url, destination, limit, timeout, cancelled in
        try download(url, to: destination, limit: limit, timeout: timeout) {
            command($0, $1, timeout: $2, captureErrors: false, cancelled: cancelled)
        }
    }

    static func download(_ url: URL, to destination: URL, limit: UInt64, timeout: Double,
                         run: (URL, [String], Double) -> CommandResult) throws {
        // curl does not follow redirects without --location. Require exactly HTTP 200.
        let response = run(URL(fileURLWithPath: "/bin/sh"),
            ["-c", #"ulimit -f "$1" || exit 1; shift; exec /usr/bin/curl "$@""#, "redmine-download", String(limit / 1024),
             "-q", "--proto", "=https", "--fail", "--silent", "--show-error",
             "--max-time", String(timeout), "--max-filesize", String(limit),
             "--output", destination.path, "--write-out", "%{http_code}", url.absoluteString],
            timeout + 1)
        guard response.ok, response.text == "200" else { throw URLError(.badServerResponse) }
    }

    func resolveNewSite(in work: URL, termination: RedmineTermination) throws
        -> (release: RedmineDistribution, newerSeries: [String]) {
        let releases = try releases(in: work, termination: termination)
        let supported = RedmineDistribution.supportedSeries
        guard let selected = releases.first(where: { supported.contains($0.number.series) }) else {
            throw LocalWebError(StoredMessage("redmine.release-no-supported-series", supported.sorted().joined(separator: ", ")))
        }
        return (try verify(selected, in: work, termination: termination), newerSeries(in: releases, than: selected.number))
    }

    func resolve(recorded: RedmineDistribution, in work: URL, termination: RedmineTermination) throws -> RedmineDistribution {
        if recorded == .legacy { return .legacy }
        return try resolve(version: recorded.version, recorded: recorded, in: work, termination: termination)
    }

    func resolve(version: String, in work: URL, termination: RedmineTermination) throws -> RedmineDistribution {
        try resolve(version: version, recorded: nil, in: work, termination: termination)
    }

    private func resolve(version: String, recorded: RedmineDistribution?, in work: URL,
                         termination: RedmineTermination) throws -> RedmineDistribution {
        let releases = try releases(in: work, termination: termination)
        guard let selected = releases.first(where: { $0.version == version }) else {
            throw LocalWebError(StoredMessage("redmine.release-not-listed", version))
        }
        return try verify(selected, recorded: recorded, in: work, termination: termination)
    }

    func checkForUpdates(installedVersion: String, in work: URL, termination: RedmineTermination) throws -> RedmineUpdateCheck {
        guard RedmineVersion.isStable(installedVersion) else {
            throw LocalWebError(StoredMessage("redmine.update-version-unknown"))
        }
        let installed = RedmineVersion(installedVersion)
        let releases = try releases(in: work, termination: termination)
        let selected = releases.first { $0.number.series == installed.series && $0.number > installed }
        let verified = try selected.map { try verify($0, in: work, termination: termination) }
        return RedmineUpdateCheck(installedVersion: installedVersion, candidate: verified,
                                  newerSeries: newerSeries(in: releases, than: installed))
    }

    private func newerSeries(in releases: [RedmineDistribution], than version: RedmineVersion) -> [String] {
        var seen: Set<String> = [version.series]
        return releases.map(\.number).filter { $0 > version && seen.insert($0.series).inserted }.map(\.series)
    }

    private func releases(in work: URL, termination: RedmineTermination) throws -> [RedmineDistribution] {
        let index = try metadata("released.txt", limit: 512 * 1024, in: work, termination: termination)
        return try RedmineDistribution.candidates(index)
    }

    private func verify(_ selected: RedmineDistribution, recorded: RedmineDistribution? = nil, in work: URL,
                        termination: RedmineTermination) throws -> RedmineDistribution {
        let name = selected.archive + ".sha256"
        let sidecar = try metadata(name, limit: 1024, in: work, termination: termination)
        let record = sidecar.hasSuffix("\r\n") ? String(sidecar.dropLast())
            : sidecar.hasSuffix("\n") ? String(sidecar.dropLast()) : sidecar
        let parts = record.components(separatedBy: "  ")
        guard parts.count == 2, matches(parts[0], #"^[0-9a-fA-F]{64}\z"#), parts[1] == selected.archive else {
            throw LocalWebError(StoredMessage("redmine.release-invalid", name))
        }
        guard parts[0].lowercased() == selected.sha256,
              recorded == nil || recorded == selected,
              selected.version != RedmineRelease.version || selected == .legacy else {
            throw LocalWebError(StoredMessage("redmine.release-checksum-mismatch", selected.version))
        }
        return selected
    }

    private func metadata(_ name: String, limit: UInt64, in work: URL, termination: RedmineTermination) throws -> String {
        let file = work.appending(path: name)
        defer { try? removeIfPresent(file) }
        do {
            try fetch(RedmineDistribution.base.appending(path: name), file, limit, 25, { termination.requested })
        } catch {
            throw LocalWebError(StoredMessage("redmine.release-fetch-failed", name))
        }
        guard (try? RedmineArchive.regularSize(file, limit: limit)) != nil,
              let text = try? String(contentsOf: file, encoding: .utf8) else {
            throw LocalWebError(StoredMessage("redmine.release-invalid", name))
        }
        return text
    }

    func extract(_ distribution: RedmineDistribution, archive: URL?, in work: URL,
                 termination: RedmineTermination, trace: RestoreTrace? = nil, progress: (String) -> Void) throws -> URL {
        trace?.update(archive == nil ? .download : .copyApp)
        progress(coreText("redmine.install-download"))
        let tarball = work.appending(path: distribution.archive)
        if let archive {
            try fs.copyItem(at: archive, to: tarball)
        } else {
            do {
                try fetch(distribution.archiveURL, tarball,
                          256 * 1024 * 1024, 300, { termination.requested })
            } catch { throw LocalWebError(StoredMessage("redmine.download-failed")) }
        }
        trace?.update(.checksum)
        guard try fileDigest(tarball).sha256 == distribution.sha256 else {
            throw LocalWebError(StoredMessage("redmine.download-checksum-mismatch"))
        }
        trace?.update(.extract)
        progress(coreText("redmine.install-extract"))
        let result = command(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", tarball.path, "-C", work.path], timeout: 120,
                             cancelled: { termination.requested })
        guard result.ok else { throw LocalWebError(StoredMessage("redmine.extraction-failed")) }
        let app = work.appending(path: "redmine-\(distribution.version)")
        try requireRealDirectory(app)
        return app
    }
}

extension LocalStack {
    public func checkRedmineUpdates(id: String, expectedCreationID: UUID? = nil) throws -> RedmineUpdateCheck {
        let version = try locked {
            let context = try redmineContext(id)
            if let expectedCreationID, expectedCreationID != context.creationId { throw CreationMismatch() }
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            guard !entryIsMissing(context.journalFile) else {
                throw LocalWebError(StoredMessage("redmine.update-version-unknown"))
            }
            let journal = try RedmineContext.readLocalJournal(context.files)
            guard journal.stage == .complete, journal.distribution != nil else {
                throw LocalWebError(StoredMessage("redmine.update-version-unknown"))
            }
            try journal.verifyLocalWorkspace(context)
            return journal.version
        }
        let work = fs.temporaryDirectory.appending(path: "redmine-update-" + UUID().uuidString)
        try fs.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? removeIfPresent(work) }
        return try RedmineReleaseSource.current.checkForUpdates(installedVersion: version, in: work,
                                                                termination: RedmineTermination(handleSignals: false))
    }
}

extension RedmineSoftware {
    func checkRubyRequirement(in verifiedApp: URL) throws {
        let script = #"""
            require "bundler"
            definition = Bundler::Dsl.evaluate(ARGV.fetch(0), nil, {})
            requirement = definition.ruby_version
            exit 0 unless requirement
            actual = Bundler::RubyVersion.system
            if requirement.diff(actual)
              puts requirement.to_s
              puts actual.to_s
              exit 10
            end
            """#
        let result = command(ruby, ["-e", script, verifiedApp.appending(path: "Gemfile").path],
                             timeout: 15, captureErrors: false, workingDirectory: verifiedApp)
        if result.ok { return }
        let lines = result.text.split(whereSeparator: \.isNewline).map(String.init)
        if result.code == 10, lines.count == 2 {
            throw LocalWebError(StoredMessage("redmine.ruby-version-mismatch", lines[0], lines[1]))
        }
        throw LocalWebError(StoredMessage("redmine.ruby-requirement-invalid"))
    }
}

#if DEBUG
extension LocalStack {
    // Explicit file-backed seam for the disposable CLI verifier. Stable builds omit it.
    package func withRedmineTrialFixture<T>(_ folder: URL, run: () throws -> T) rethrows -> T {
        let fixture = RedmineReleaseSource { url, destination, limit, _, cancelled in
            try withoutActuallyEscaping(cancelled) {
                try RedmineArchive.copy(folder.appending(path: url.lastPathComponent), to: destination, limit: limit, cancelled: $0)
            }
        }
        return try RedmineReleaseSource.$current.withValue(fixture, operation: run)
    }
}
#endif
