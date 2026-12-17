import Darwin
import Foundation

public struct RedmineImportCheck: Codable, Sendable {
    public let item: String
    public let passed: Bool
    public let detail: String?
}

public struct RedmineImportReport: Codable, Sendable {
    public fileprivate(set) var checks: [RedmineImportCheck] = []
    public fileprivate(set) var ignoredFiles: [String] = []
    public fileprivate(set) var redmineImage: String?
    public fileprivate(set) var databaseImage: String?
    public fileprivate(set) var databaseVersion: String?
    public fileprivate(set) var counts: [String: UInt64] = [:]
    public fileprivate(set) var attachmentFiles = 0
    public fileprivate(set) var attachmentBytes: UInt64 = 0
    public fileprivate(set) var missingAttachments = 0
    public fileprivate(set) var unreferencedAttachments = 0
    public fileprivate(set) var encryptedValues = 0
    public fileprivate(set) var missingMigrations = 0
    public fileprivate(set) var unknownMigrations = 0
    public fileprivate(set) var plugins: [String] = []
    public fileprivate(set) var requiredBytes: UInt64 = 0
    public fileprivate(set) var availableBytes: UInt64 = 0
    public fileprivate(set) var originallyEnabled: [String: Bool] = [:]
    public var passed: Bool { checks.allSatisfy(\.passed) }

    package func forDashboard(_ stack: LocalStack) -> Self {
        var copy = self
        copy.checks = checks.map { .init(item: $0.item, passed: $0.passed, detail: $0.detail.map(stack.redacted)) }
        return copy
    }

    mutating func check<T>(_ key: String, _ body: () throws -> T) -> T? {
        do {
            let result = try body()
            checks.append(.init(item: key, passed: true, detail: nil))
            return result
        } catch {
            checks.append(.init(item: key, passed: false, detail: error.localizedDescription))
            return nil
        }
    }
}

public enum RedmineImportStage: String, CaseIterable, Codable, Sendable, Comparable {
    case checked, copied, dump, attachments, prepared, loaded, verified, integrations, probed, complete

    public var label: String { coreText("redmine.import.stage." + rawValue) }

    var step: RestoreStep {
        switch self {
        case .checked: .inspectFolder
        case .copied: .copyImport
        case .dump: .expandSQL
        case .attachments: .expandFiles
        case .prepared: .prepareRedmine
        case .loaded: .loadSQL
        case .verified: .verifyImport
        case .integrations: .disableIntegrations
        case .probed: .probeImport
        case .complete: .registerImport
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.index < rhs.index
    }

    private var index: Int { Self.allCases.firstIndex(of: self)! }
    fileprivate var next: Self { self == .complete ? .complete : Self.allCases[index + 1] }
}

// Only observed state is reported. A failed registry read must not enable discard.
package enum RedmineImportDisposition: String, Sendable {
    case absent, retry, partial, registered, unknown
}

public struct RedmineImportProgress: Codable, Sendable {
    public let site: String
    public let name: String
    public let attempt: UUID
    public let started: Date
    public fileprivate(set) var completed: RedmineImportStage
    public fileprivate(set) var current: RedmineImportStage?
    public fileprivate(set) var failure: String?
    public fileprivate(set) var originallyEnabled: [String: Bool]?
    public fileprivate(set) var webhookCount: UInt64?
    public fileprivate(set) var mailDeliveryDisabled: Bool?
    public fileprivate(set) var unreferencedAttachments: Int?

    package func forDashboard(_ stack: LocalStack) -> Self {
        var copy = self
        copy.failure = failure.map(stack.redacted)
        return copy
    }
}

public final class RedmineImportCancellation: Sendable {
    fileprivate let termination: RedmineTermination

    public init(handleSignals: Bool = false) {
        termination = RedmineTermination(handleSignals: handleSignals)
    }

    var requested: Bool { termination.requested }
    public func cancel() { termination.request() }
}

struct RedmineImportInput {
    static let archives = ["db.sql.gz", "files.tar.gz", "config.tar.gz"]

    static func inventory(_ folder: URL) throws -> [String] {
        try requireRealDirectory(folder)
        let names = try fs.contentsOfDirectory(atPath: folder.path)
        let required = Set(archives + ["SHA256SUMS"])
        let missing = required.subtracting(names)
        guard missing.isEmpty else {
            throw LocalWebError(StoredMessage("redmine.import.missing", missing.sorted().joined(separator: ", ")))
        }
        return names.filter { !required.contains($0) }.sorted()
    }

    static func manifest(_ folder: URL) throws -> [String: String] {
        let path = folder.appending(path: "SHA256SUMS")
        _ = try RedmineArchive.regularSize(path, limit: 4096)
        let data = try Data(contentsOf: path)
        guard data.count <= 4096, let value = String(data: data, encoding: .utf8) else { throw manifestError }
        var result: [String: String] = [:]
        for line in value.split(separator: "\n", omittingEmptySubsequences: false).dropLast(value.hasSuffix("\n") ? 1 : 0) {
            guard line.count >= 67 else { throw manifestError }
            let hash = String(line.prefix(64)).lowercased()
            let separator = line.dropFirst(64).prefix(2)
            let name = String(line.dropFirst(66))
            guard matches(hash, #"^[0-9a-f]{64}\z"#), separator == "  " || separator == " *",
                  archives.contains(name), result.updateValue(hash, forKey: name) == nil else { throw manifestError }
        }
        guard result.count == archives.count else { throw manifestError }
        return result
    }

    static func verify(_ folder: URL, hashes: [String: String], files: [String] = archives,
                       trace: RestoreTrace? = nil, cancelled: () -> Bool) throws -> UInt64 {
        var size: UInt64 = 0
        for name in files {
            let file = folder.appending(path: name)
            trace?.update(.hash)
            let digest = try RedmineArchive.digest(file, trace: trace, cancelled: cancelled)
            guard digest.sha256 == hashes[name] else {
                throw LocalWebError(StoredMessage("redmine.import.hash", name))
            }
            size += digest.size
        }
        return size
    }

    static func inspect(_ folder: URL, report: inout RedmineImportReport, local: URL,
                        trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool) -> [String: String]? {
        trace?.update(.readSource)
        guard let ignored = report.check("input", { try inventory(folder) }) else { return nil }
        report.ignoredFiles = ignored
        guard let hashes = report.check("checksums", { try manifest(folder) }),
              let compressed = report.check("hashes", { try verify(folder, hashes: hashes, trace: trace, cancelled: cancelled) })
        else { return nil }

        trace?.update(.inspectConfig)
        if let config = report.check("config", {
            try RedmineArchive.scan(folder.appending(path: "config.tar.gz"), selecting: "compose.yaml",
                                    limit: 64 * 1024 * 1024, trace: trace, cancelled: cancelled)
        }), let compose = config.selected.flatMap({ String(data: $0, encoding: .utf8) }) {
            report.redmineImage = image("redmine", in: compose)
            report.databaseImage = image("mariadb", in: compose)
        }

        trace?.update(.scan)
        let sql = report.check("dump", {
            try RedmineImportSQL.scan(folder.appending(path: "db.sql.gz"), trace: trace, cancelled: cancelled)
        })
        if let sql {
            report.databaseVersion = sql.server
            report.counts = sql.counts
            report.encryptedValues = sql.encrypted
            let missing = RedmineRelease.migrationIDs.subtracting(sql.migrations).count
            let unknown = sql.migrations.subtracting(RedmineRelease.migrationIDs).count
            report.missingMigrations = missing
            report.unknownMigrations = unknown
            report.plugins = sql.plugins.sorted()
            report.originallyEnabled = sql.integration
            if report.originallyEnabled["webhooks_enabled"] == nil { report.originallyEnabled["webhooks_enabled"] = false }
            if sql.counts["repositories", default: 0] > 0 {
                if report.originallyEnabled["autofetch_changesets"] == nil { report.originallyEnabled["autofetch_changesets"] = true }
            } else { report.originallyEnabled.removeValue(forKey: "autofetch_changesets") }
            _ = report.check("migrations") {
                guard missing == 0 && unknown == 0 else {
                    throw LocalWebError(StoredMessage("redmine.import.migrations", String(missing), String(unknown)))
                }
            }
            _ = report.check("plugins") {
                guard sql.plugins.isEmpty else {
                    throw LocalWebError(StoredMessage("redmine.import.plugins", sql.plugins.sorted().joined(separator: ", ")))
                }
            }
            _ = report.check("encrypted") {
                guard sql.encrypted == 0 else { throw LocalWebError(StoredMessage("redmine.import.encrypted", String(sql.encrypted))) }
            }
        }
        trace?.update(.inspectFiles)
        let files = report.check("archive", {
            try RedmineArchive.scan(folder.appending(path: "files.tar.gz"), trace: trace, cancelled: cancelled)
        })
        if let files {
            report.attachmentFiles = files.files.count
            report.attachmentBytes = files.bytes
            if let sql {
                trace?.update(.checkReferences)
                var missing = 0
                for (index, reference) in sql.references.enumerated() {
                    if !files.files.contains(reference.key) { missing += reference.value }
                    trace?.amount(UInt64(index + 1), of: UInt64(sql.references.count), unit: .items)
                }
                report.missingAttachments = missing
                report.unreferencedAttachments = files.files.subtracting(sql.references.keys).count
                _ = report.check("references") {
                    guard missing == 0 else { throw LocalWebError(StoredMessage("redmine.import.references", String(missing))) }
                }
            }
        }

        trace?.update(nil)
        if let sql, let files {
            // Include the compressed staging copy, expanded attachments, expanded SQL,
            // and four SQL sizes for the DB and its indexes. Reserve 1 GiB for app/gems and headroom.
            let needed = compressed + files.bytes + sql.bytes * 5 + 1_073_741_824
            report.requiredBytes = needed
            report.availableBytes = (try? fs.attributesOfFileSystem(forPath: local.path)[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
            let available = report.availableBytes
            _ = report.check("capacity") {
                guard available >= needed else { throw LocalWebError(StoredMessage("redmine.import.capacity")) }
            }
        }
        return hashes
    }

    private static let manifestError = LocalWebError(StoredMessage("redmine.import.manifest"))

    private static func image(_ product: String, in compose: String) -> String? {
        let pattern = #"(?m)^[ \t]+image:[ \t]+['"]?("# + product
            + #":[0-9][A-Za-z0-9._-]{0,79})(?:@sha256:[0-9a-f]{64})?['"]?[ \t]*(?:#.*)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: compose, range: NSRange(compose.startIndex..., in: compose)),
              let range = Range(match.range(at: 1), in: compose) else { return nil }
        return String(compose[range])
    }
}

private struct RedmineImportRecord: Codable {
    let site: Site
    let folder: URL
    let identity: FolderIdentity
    let shared: FolderIdentity
    var hashes: [String: String]
    var report: RedmineImportReport
    var progress: RedmineImportProgress
    var workspace: FolderIdentity?
}

extension LocalStack {
    private var redmineImportRoot: URL { layout.root.appending(path: "redmine-import") }

    private func importDirectory(_ id: String) -> URL { redmineImportRoot.appending(path: id) }

    func redmineImportedFromBackup(_ journal: RedmineJournal) -> Bool {
        guard let record = try? readImport(journal.site) else { return false }
        return record.progress.completed == .complete &&
            record.site.creationId == journal.creationId && record.workspace == journal.workspace
    }

    func verifyTemporaryImportOwner(_ context: RedmineContext, journal: RedmineJournal) throws {
        // A staged restore has its own install journal, separate from the registered site.
        guard context.files.root == layout.root.appending(path: "redmine/" + context.site.id),
              let record = try readImport(context.site.id), record.progress.completed != .complete else { return }
        guard record.site.creationId == context.creationId, record.workspace == journal.workspace,
              record.shared == journal.sharedIdentity, record.progress.completed >= .attachments,
              record.progress.completed < .probed, journal.stage == .database ||
                (record.progress.completed == .attachments && journal.stage == .dataDirectory),
              try !SiteRegistry(context.settings).sites.contains(where: { $0.id == context.site.id })
        else { throw CreationMismatch() }
    }

    func requireNoRedmineImport(_ id: String) throws {
        // Successful receipts remain visible in status; their registered workspace
        // is independently protected by the normal creation checks.
        if let record = try readImport(id), record.progress.completed != .complete {
            throw LocalWebError(StoredMessage("redmine.import.retained"))
        }
    }

    public func redmineImports() throws -> [RedmineImportProgress] {
        if entryIsMissing(redmineImportRoot) { return [] }
        try requireRedminePrivate(redmineImportRoot, mode: 0o700, type: S_IFDIR)
        return try fs.contentsOfDirectory(atPath: redmineImportRoot.path).sorted().compactMap { id in
            guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { return nil }
            return try readImport(id)?.progress
        }
    }

    /// Best-effort records for status and dashboard display. Safety decisions must
    /// continue to use `redmineImports()` or `readImport(_:)` and fail closed.
    public func redmineImportDisplayRecords() -> [RedmineImportProgress] {
        guard (try? validateProductHome(allowingEmpty: true)) != nil,
              !entryIsMissing(redmineImportRoot),
              (try? requireRedminePrivate(redmineImportRoot, mode: 0o700, type: S_IFDIR)) != nil,
              let ids = try? fs.contentsOfDirectory(atPath: redmineImportRoot.path) else { return [] }
        return ids.sorted().compactMap { id in
            guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { return nil }
            return try? readImport(id)?.progress
        }
    }

    public func checkRedmineImport(from folder: URL, id: String, name: String? = nil,
                                   cancellation: RedmineImportCancellation? = nil,
                                   reporter: RedmineRestoreReporter? = nil) -> RedmineImportReport {
        let trace = reporter.map(RestoreTrace.init)
        trace?.start(.inspectFolder, plan: [.inspectFolder], source: folder)
        var report = RedmineImportReport()
        _ = report.check("site") {
            let context = try importContext(id: id, name: name)
            try requireAvailableImportSite(context)
        }
        _ = RedmineImportInput.inspect(folder, report: &report, local: layout.root, trace: trace,
                                      cancelled: { cancellation?.requested == true })
        trace?.finish(report.passed ? nil : .verification)
        return report
    }

    @discardableResult
    public func importRedmine(from folder: URL? = nil, id: String, name: String? = nil,
                              retry: Bool = false, archive: URL? = nil, gemCache: URL? = nil,
                              cancellation: RedmineImportCancellation = .init(), reporter: RedmineRestoreReporter? = nil,
                              progress: (RedmineImportProgress) -> Void = { _ in }) throws -> RedmineImportReport {
        let trace = reporter.map(RestoreTrace.init)
        trace?.start(.inspectFolder, plan: retry ? [.inspectFolder] : RestoreStep.hyperV, source: folder)
        do {
            let result = try locked(wait: false) { try performImport() }
            trace?.finish(result.passed ? nil : .verification)
            return result
        } catch {
            trace?.finish(RestoreCause(error))
            throw error
        }

        func performImport() throws -> RedmineImportReport {
            if !retry { try requireRedmineMaintenanceAccess(id) }
            var saved: RedmineImportRecord
            let settings = try redmineOperationSettings(for: id)
            let file = importDirectory(id)
            let context: RedmineContext
            let stop = cancellation.termination
            if retry {
                guard let record = try readImport(id) else { throw LocalWebError(StoredMessage("redmine.import.no-attempt")) }
                saved = record
                trace?.update(.readSource, source: saved.folder)
                context = try RedmineContext(settings: settings, site: saved.site, home: layout.root)
                guard saved.shared == (try FolderIdentity(settings.sharedRoot)) else { throw CreationMismatch() }
                if saved.progress.completed == .complete { return saved.report }
                try prepareInterruptedImport(context, record: saved)
                if saved.progress.completed == .probed,
                   try SiteRegistry(settings).sites.contains(saved.site) {
                    trace?.begin(.registerImport, plan: [.inspectFolder, .registerImport])
                    try finishRedmineImport(&saved, context: context, progress: progress)
                    return saved.report
                }
            } else {
                guard let folder else { throw LocalWebError(StoredMessage("redmine.import.no-input")) }
                context = try importContext(id: id, name: name)
                try requireAvailableImportSite(context)
                var report = RedmineImportReport()
                guard let hashes = RedmineImportInput.inspect(folder, report: &report, local: layout.root, trace: trace,
                                                            cancelled: { stop.requested }), report.passed else { return report }
                try checkImportCancellation(stop)
                try directory(redmineImportRoot, privateAccess: true)
                try requireRedminePrivate(redmineImportRoot, mode: 0o700, type: S_IFDIR)
                let attempt = UUID()
                let staging = redmineImportRoot.appending(path: ".\(attempt)")
                try fs.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? removeIfPresent(staging) }
                saved = try RedmineImportRecord(site: context.site, folder: folder, identity: FolderIdentity(staging),
                    shared: FolderIdentity(settings.sharedRoot), hashes: hashes, report: report,
                    progress: .init(site: id, name: context.site.name, attempt: attempt, started: Date(), completed: .checked))
                try writeImport(saved, to: staging)
                try fs.moveItem(at: staging, to: file)
                progress(saved.progress)
            }
            do {
                try requireAvailableImportSite(context, attempt: saved)
                if retry {
                    // Verify the source again, including when the manifest itself was left unchanged.
                    let hashes = try RedmineImportInput.manifest(saved.folder)
                    _ = try RedmineImportInput.verify(saved.folder, hashes: hashes, trace: trace, cancelled: { stop.requested })
                    if hashes != saved.hashes {
                        var report = RedmineImportReport()
                        guard RedmineImportInput.inspect(saved.folder, report: &report, local: layout.root, trace: trace,
                                                         cancelled: { stop.requested }) != nil, report.passed else {
                            throw LocalWebError(StoredMessage("redmine.import.changed",
                                report.checks.compactMap(\.detail).joined(separator: "\n")))
                        }
                        try removeImportWorkspace(saved, context: context)
                        saved.workspace = nil
                        saved.hashes = hashes
                        saved.report = report
                        saved.progress.completed = .checked
                        saved.progress.originallyEnabled = nil
                        saved.progress.webhookCount = nil
                        saved.progress.mailDeliveryDisabled = nil
                        saved.progress.unreferencedAttachments = nil
                        try writeImport(saved, to: file)
                    }
                }
                let remaining = RedmineImportStage.allCases.filter { $0 > saved.progress.completed }.map(\.step)
                trace?.update(nil, plan: [.inspectFolder] + remaining)
                try runRedmineImport(&saved, context: context, archive: archive, gemCache: gemCache,
                                     termination: stop, trace: trace, progress: progress)
                return saved.report
            } catch {
                if stop.requested,
                   try !SiteRegistry(settings).sites.contains(saved.site) {
                    try discardRedmineImport(saved, context: context)
                    throw LocalWebError(StoredMessage("redmine.import.cancelled"))
                }
                if saved.workspace != nil, try !SiteRegistry(settings).sites.contains(saved.site) {
                    // Keep only the retry record. A failed install must not reserve a partial workspace.
                    try removeImportWorkspace(saved, context: context)
                    try removeIfPresent(file.appending(path: "work"))
                    saved.workspace = nil
                    saved.progress.completed = .checked
                    saved.progress.current = nil
                }
                saved.progress.failure = error.localizedDescription
                try writeImport(saved, to: file)
                progress(saved.progress)
                throw error
            }
        }
    }

    package func redmineImportDisposition(id: String) -> RedmineImportDisposition {
        do {
            guard let record = try readImport(id) else { return .absent }
            let settings = try redmineSettings()
            if try SiteRegistry(settings).sites.contains(record.site) { return .registered }
            let context = try RedmineContext(settings: settings, site: record.site, home: layout.root)
            try requireAvailableImportSite(context, attempt: record)
            return entryIsMissing(context.files.root) ? .retry : .partial
        } catch { return .unknown }
    }

    public func discardRedmineImport(id: String) throws {
        try locked(wait: false) {
            guard let record = try readImport(id) else { throw LocalWebError(StoredMessage("redmine.import.no-attempt")) }
            let context = try RedmineContext(settings: redmineSettings(), site: record.site, home: layout.root)
            try prepareInterruptedImport(context, record: record)
            try discardRedmineImport(record, context: context)
        }
    }

    // Refuse before the retry error handler can rewrite the progress record
    // or dispose of a workspace that is still in use.
    private func prepareInterruptedImport(_ context: RedmineContext, record: RedmineImportRecord) throws {
        if !entryIsMissing(context.temporaryBackupDB) {
            let journal = try context.journal()
            guard record.workspace == journal.workspace, record.shared == journal.sharedIdentity,
                  record.progress.completed < .probed else { throw CreationMismatch() }
            _ = try withLocalLock(at: context.supervisorLock, wait: false) {
                try retireStoppedRedmineChildrenLocked(context, owner: .workspace(journal))
            }
        }
        try requireRedmineMaintenanceAccess(context.site.id)
    }

    private func importContext(id: String, name: String?) throws -> RedmineContext {
        let settings = try redmineSettings()
        let site = Site(id: id, name: name ?? id, path: id, kind: .redmine, database: "lw_\(id)",
                        creationId: UUID(), redmine: RedmineRegistration())
        try site.validate(in: settings)
        return try RedmineContext(settings: settings, site: site, home: layout.root)
    }

    private func requireAvailableImportSite(_ context: RedmineContext, attempt: RedmineImportRecord? = nil) throws {
        let id = context.site.id
        if let existing = try SiteRegistry(context.settings).sites.first(where: { $0.id == id }) {
            if existing.kind == .redmine {
                try RedmineContext(settings: context.settings, site: existing, home: layout.root).requireRedmineRegistered()
            }
            throw LocalWebError(StoredMessage("redmine.import.id"))
        }
        if attempt == nil { try requireNoRedmineImport(id) }
        let folder = context.files.root
        guard entryIsMissing(layout.root.appending(path: "redmine-unregistration/\(id).json")),
              entryIsMissing(folder) || attempt?.workspace == (try? FolderIdentity(folder)) && attempt?.workspace != nil
        else { throw LocalWebError(StoredMessage("redmine.create-retained-data")) }
        try requireNoSharedRedmineGenerations(context)
    }

    private func readImport(_ id: String) throws -> RedmineImportRecord? {
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else {
            throw LocalWebError(StoredMessage("redmine.invalid-site-id"))
        }
        let folder = importDirectory(id)
        if entryIsMissing(folder) { return nil }
        try requireRedminePrivate(redmineImportRoot, mode: 0o700, type: S_IFDIR)
        try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
        let file = folder.appending(path: "import.json")
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let record = try decode(RedmineImportRecord.self, from: file)
        guard record.site.id == id, record.progress.site == id, record.site.creationId != nil,
              record.identity == (try FolderIdentity(folder)) else { throw CreationMismatch() }
        return record
    }

    private func writeImport(_ record: RedmineImportRecord, to folder: URL) throws {
        guard record.identity == (try FolderIdentity(folder)) else { throw CreationMismatch() }
        try writeRedminePrivate(JSONEncoder().encode(record), to: folder.appending(path: "import.json"))
    }

    private func discardRedmineImport(_ record: RedmineImportRecord, context: RedmineContext) throws {
        guard record.progress.completed != .complete, record.shared == (try FolderIdentity(context.settings.sharedRoot)),
              try !SiteRegistry(context.settings).sites.contains(record.site)
        else { throw CreationMismatch() }
        let folder = importDirectory(context.site.id)
        guard try readImport(context.site.id)?.progress.attempt == record.progress.attempt,
              record.identity == (try FolderIdentity(folder)) else { throw CreationMismatch() }
        try removeImportWorkspace(record, context: context)
        try fs.removeItem(at: folder)
    }

    private func removeImportWorkspace(_ record: RedmineImportRecord, context: RedmineContext) throws {
        if entryIsMissing(context.files.root) { return }
        guard record.workspace == (try FolderIdentity(context.files.root)) else { throw CreationMismatch() }
        if !entryIsMissing(context.journalFile) {
            let journal = try context.journal()
            guard journal.creationId == record.site.creationId else { throw CreationMismatch() }
            try withLocalLock(at: context.supervisorLock, wait: false) {
                try cleanRedmineChildren(context, workspace: journal)
                if journal.dataIdentity != nil {
                    try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
                }
            }
        }
        try context.removeShortSocketDirectory()
        try fs.removeItem(at: context.files.root)
    }
}

private func checkImportCancellation(_ termination: RedmineTermination) throws {
    if termination.requested { throw LocalWebError(StoredMessage("redmine.import.cancelled")) }
}

extension LocalStack {
    private func runRedmineImport(_ saved: inout RedmineImportRecord, context: RedmineContext,
                                  archive: URL?, gemCache: URL?, termination: RedmineTermination,
                                  trace: RestoreTrace?, progress: (RedmineImportProgress) -> Void) throws {
        let folder = importDirectory(context.site.id)
        let work = folder.appending(path: "work")
        let sql = work.appending(path: "import.sql")
        let payloads = ["db.sql.gz", "files.tar.gz"]
        let attachments = work.appending(path: "attachments")
        let stop = { termination.requested }
        func publish(_ record: inout RedmineImportRecord, _ stage: RedmineImportStage, done: Bool) throws {
            if done { record.progress.completed = stage }
            else { trace?.begin(stage.step) }
            record.progress.current = done ? nil : stage
            record.progress.failure = nil
            try writeImport(record, to: folder)
            progress(record.progress)
            try checkImportCancellation(termination)
        }

        if saved.progress.completed < .copied {
            try publish(&saved, .copied, done: false)
            try removeIfPresent(work)
            try directory(work, privateAccess: true)
            // The config archive may contain credentials. Only its in-memory Compose metadata is used.
            for file in payloads {
                trace?.update(file == "db.sql.gz" ? .copyDump : .copyFiles)
                try RedmineArchive.copy(saved.folder.appending(path: file), to: work.appending(path: file), trace: trace, cancelled: stop)
            }
            _ = try RedmineImportInput.verify(work, hashes: saved.hashes, files: payloads, trace: trace, cancelled: stop)
            try publish(&saved, .copied, done: true)
        }
        if saved.progress.completed < .dump {
            try publish(&saved, .dump, done: false)
            try removeIfPresent(sql)
            let fd = open(sql.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CreationMismatch() }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? output.close() }
            let verified = try RedmineImportSQL.scan(work.appending(path: "db.sql.gz"), output: output, trace: trace, cancelled: stop)
            guard verified.counts == saved.report.counts, verified.migrations == RedmineRelease.migrationIDs,
                  verified.plugins.isEmpty, verified.encrypted == 0 else { throw CreationMismatch() }
            try output.synchronize()
            try publish(&saved, .dump, done: true)
        }
        if saved.progress.completed < .attachments {
            try publish(&saved, .attachments, done: false)
            try removeIfPresent(attachments)
            try directory(attachments, privateAccess: true)
            let files = try RedmineArchive.unpack(work.appending(path: "files.tar.gz"), into: attachments, trace: trace, cancelled: stop)
            guard files.count == saved.report.attachmentFiles else { throw CreationMismatch() }
            saved.progress.unreferencedAttachments = saved.report.unreferencedAttachments
            try publish(&saved, .attachments, done: true)
        }
        if saved.progress.completed < .prepared {
            try publish(&saved, .prepared, done: false)
            if !entryIsMissing(context.files.root), entryIsMissing(context.journalFile) {
                try removeImportWorkspace(saved, context: context)
                saved.workspace = nil
                try writeImport(saved, to: folder)
            }
            try installRedmineLocked(context, locale: nil, ports: nil, archive: archive, gemCache: gemCache,
                                     termination: termination, preparingImport: true, workspaceCreated: { identity in
                saved.workspace = identity
                try writeImport(saved, to: folder)
            }, trace: trace, progress: { _ in })
            let migrations = context.app.appending(path: "db/migrate")
            let installed = try fs.contentsOfDirectory(atPath: migrations.path)
                .filter { $0.hasSuffix(".rb") }
                .compactMap { UInt64($0.prefix(while: { $0 != "_" })) }
            guard Set(installed) == RedmineRelease.migrationIDs else { throw CreationMismatch() }
            if !entryIsMissing(attachments) {
                try requireRedminePrivate(attachments, mode: 0o700, type: S_IFDIR)
                if !entryIsMissing(context.attachments) {
                    guard try fs.contentsOfDirectory(atPath: context.attachments.path).isEmpty else { throw CreationMismatch() }
                    try fs.removeItem(at: context.attachments)
                }
                try fs.moveItem(at: attachments, to: context.attachments)
            }
            try requireRedminePrivate(context.attachments, mode: 0o700, type: S_IFDIR)
            try publish(&saved, .prepared, done: true)
        }

        if saved.progress.completed < .probed {
            try withLocalLock(at: context.supervisorLock, wait: false) {
                let journal = try context.journal()
                try cleanRedmineChildren(context, workspace: journal)
                let config = RedmineConfiguration(context: context, journal: journal)
                let first = saved.progress.completed.next
                try publish(&saved, first, done: false)
                let attempt = Result {
                    try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
                    #if DEBUG
                    if let probe = RestoreTrace.probeFixture { return try probe() }
                    #endif
                    try startRedmineDB(config, termination: termination)
                    let db = RedmineDatabase(configuration: config)
                    guard db.ownsSchema() else { throw CreationMismatch() }
                    if saved.progress.completed < .loaded {
                        try clearImportSchema(db)
                        let sandbox = try redmineSQLSandboxArguments(config.context.settings, required: false)
                        try importRedmineSQL(sql, config: config, termination: termination, sandbox: sandbox)
                        guard db.ownsSchema() else { throw CreationMismatch() }
                        try publish(&saved, .loaded, done: true)
                    }
                    if saved.progress.completed < .verified {
                        try publish(&saved, .verified, done: false)
                        let task = redmineRailsCommand(["db:abort_if_pending_migrations"], config: config, termination: termination)
                        guard task.ok else { throw LocalWebError(StoredMessage("redmine.restored-migrations-invalid")) }
                        try verifyImportCounts(saved.report.counts, db: db)
                        try verifyRedmineAttachments(db, attachments: context.attachments, work: work,
                                                     expected: saved.report.counts["attachments"], trace: trace)
                        try publish(&saved, .verified, done: true)
                    }
                    if saved.progress.completed < .integrations {
                        try publish(&saved, .integrations, done: false)
                        try disableImportIntegrations(saved.report.originallyEnabled, db: db)
                        saved.progress.originallyEnabled = saved.report.originallyEnabled
                        saved.progress.webhookCount = saved.report.counts["webhooks"]
                        try publish(&saved, .integrations, done: true)
                    }
                    try publish(&saved, .probed, done: false)
                    let settings = saved.report.originallyEnabled.keys.sorted().map { "Setting.\($0)? == false" }
                    let checks = (["!ActionMailer::Base.perform_deliveries", "Redmine::Plugin.all.empty?"] + settings)
                        .joined(separator: " && ")
                    let outboundCheck = redmineRailsCommand(["runner", "abort unless \(checks)"],
                                                            config: config, termination: termination)
                    guard outboundCheck.ok else { throw LocalWebError(StoredMessage("redmine.import.integrations")) }
                    try writeRedminePrivate(Data(config.rackupContents.utf8), to: config.rackup)
                    try Endpoint.tcp(config.journal.ports.puma).checkUnused()
                    try startRedminePuma(config, termination: termination)
                    saved.progress.mailDeliveryDisabled = true
                }
                try cleanRedmineChildren(context, workspace: journal)
                try attempt.get()
                try publish(&saved, .probed, done: true)
            }
        }

        trace?.begin(.registerImport)
        try requireAvailableImportSite(context, attempt: saved)
        try publish(&saved, .complete, done: false)
        // A registered site must already be install-complete, even if the process
        // exits between updating the shared registry and writing the local receipt.
        var journal = try context.journal()
        guard saved.workspace == journal.workspace, !journal.savedLAN.enabled else { throw CreationMismatch() }
        journal.stage = .complete
        journal.installedAt = Date()
        try writeRedmineJournal(journal, context: context)
        try checkImportCancellation(termination)
        try SiteRegistry.apply(.add(SiteRegistry.registration(for: context.site)), id: context.site.id, in: context.settings)
        try finishRedmineImport(&saved, context: context, progress: progress)
    }

    private func finishRedmineImport(_ saved: inout RedmineImportRecord, context: RedmineContext,
                                     progress: (RedmineImportProgress) -> Void) throws {
        let journal = try context.journal()
        guard saved.workspace == journal.workspace, !journal.savedLAN.enabled, journal.stage == .complete,
              saved.progress.completed == .probed else { throw CreationMismatch() }
        let folder = importDirectory(context.site.id)
        try removeIfPresent(folder.appending(path: "work"))
        saved.progress.completed = .complete
        saved.progress.current = nil
        saved.progress.failure = nil
        try writeImport(saved, to: folder)
        progress(saved.progress)
    }
}

private func clearImportSchema(_ db: RedmineDatabase) throws {
    guard db.ownsSchema() else { throw CreationMismatch() }
    let schema = db.context.database
    let result = db.query("""
        SELECT TABLE_NAME FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = '\(schema)' AND TABLE_NAME <> '_localweb_install';
        """)
    let names = result.text.split(whereSeparator: \.isNewline)
    guard result.ok, names.allSatisfy({ matches(String($0), #"^[a-z][a-z0-9_]{0,63}\z"#) }) else {
        throw CreationMismatch()
    }
    if !names.isEmpty {
        let qualified = names.map { "`\(schema)`.`\($0)`" }.joined(separator: ", ")
        guard db.query("SET FOREIGN_KEY_CHECKS=0; DROP TABLE \(qualified);", timeout: 60).ok else {
            throw LocalWebError(StoredMessage("redmine.sql-import-failed"))
        }
    }
}

private func verifyImportCounts(_ expected: [String: UInt64], db: RedmineDatabase) throws {
    let schema = db.context.database
    let columns = RedmineImportSQL.tables.map { "(SELECT COUNT(*) FROM `\(schema)`.`\($0)`)" }.joined(separator: ",")
    let result = db.query("SELECT \(columns);", timeout: 45)
    let counts = result.text.split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }
    guard result.ok, counts.count == RedmineImportSQL.tables.count,
          Dictionary(uniqueKeysWithValues: zip(RedmineImportSQL.tables, counts)) == expected else {
        throw LocalWebError(StoredMessage("redmine.restored-counts-mismatch"))
    }
}

func disableImportIntegrations(_ settings: [String: Bool], db: RedmineDatabase) throws {
    guard db.ownsSchema() else { throw CreationMismatch() }
    let schema = db.context.database
    for name in ["webhooks_enabled", "autofetch_changesets"] where settings[name] != nil {
        let changed = db.query("""
            START TRANSACTION;
            UPDATE `\(schema)`.settings SET value='0' WHERE BINARY name='\(name)' AND NOT (value <=> '0');
            INSERT INTO `\(schema)`.settings (name,value,updated_on)
              SELECT '\(name)','0',NOW() WHERE NOT EXISTS (
                SELECT 1 FROM `\(schema)`.settings WHERE BINARY name='\(name)'
              );
            COMMIT;
            """)
        guard changed.ok else { throw LocalWebError(StoredMessage("redmine.import.integrations")) }
    }
}
