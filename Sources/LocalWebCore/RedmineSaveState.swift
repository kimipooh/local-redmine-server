import CryptoKit
import Darwin
import Foundation
import OSLog

extension RedmineBackupManifest {
    func digest(sql: URL, attachments: URL, paths: Set<String>, options: RedmineBackupOptions,
                cancelled: () -> Bool) throws -> String {
        struct Attachment: Encodable {
            let path: String
            let size: UInt64
            let sha256: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let dump = try comparableDump(sql)
        var hash = SHA256()
        hash.update(data: dump.prefix)
        var remaining = dump.sql[...]
        while !remaining.isEmpty {
            if cancelled() { throw CancellationError() }
            let block = remaining.prefix(1_048_576)
            hash.update(data: block)
            remaining = remaining.dropFirst(block.count)
        }
        let files = try paths.sorted().map { path in
            if cancelled() { throw CancellationError() }
            let digest = try fileDigest(attachments.appending(path: path), cancelled: cancelled)
            return Attachment(path: path, size: digest.size, sha256: digest.sha256)
        }
        // Hash a structured record so paths and option values cannot alias one another.
        let configuration = try encoder.encode(options)
        hash.update(data: Data([0]))
        hash.update(data: try encoder.encode(files))
        hash.update(data: configuration)
        hash.update(data: try encoder.encode(plugins))
        hash.update(data: try encoder.encode([charset, collation, locale, String(requiresDatabaseCipherKey)]))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// Ephemeral only. Never include secret digests in the archive, status or operation log.
struct RedmineRuntimeFingerprint: Equatable {
    private var entries: [String: String] = [:]

    init(_ config: RedmineConfiguration, termination: RedmineTermination) throws {
        let context = config.context
        try requireRealDirectory(context.app)
        try requireRealDirectory(context.secrets, mayBeMissing: true)
        var roots = [context.app.appending(path: "config"), context.app.appending(path: "plugins"),
                     config.bundleConfig, context.cipherKey, context.restoredOptions,
                     context.secrets.appending(path: "app"), context.secrets.appending(path: "rails")]
        let names = try fs.contentsOfDirectory(atPath: context.app.path)
        roots += names.filter { $0.hasPrefix("Gemfile") }.map { context.app.appending(path: $0) }
        while let file = roots.popLast() {
            try termination.checkSave()
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw CreationMismatch()
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                entries[file.path] = "directory"
                roots += try fs.contentsOfDirectory(at: file, includingPropertiesForKeys: nil)
            case S_IFREG:
                entries[file.path] = try fileDigest(file, cancelled: { termination.requested }).sha256
            default: throw CreationMismatch()
            }
        }
    }
}

struct RedmineStoppedFingerprint {
    private struct FileStamp: Encodable {
        let path: String
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ path: String, _ info: stat) {
            self.path = path
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    static func attachments(_ context: RedmineContext) throws -> String {
        try tree(context.attachments)
    }

    static func settings(_ context: RedmineContext) throws -> String {
        let files = [context.app.appending(path: "config/configuration.yml"), context.restoredOptions, context.cipherKey]
        return try files.map { file in
            guard !entryIsMissing(file) else { return "-" }
            return try fileDigest(file).sha256
        }.joined(separator: ":")
    }

    static func database(_ context: RedmineContext) throws -> String {
        try tree(context.files.data)
    }

    private static func tree(_ root: URL) throws -> String {
        try requireRedminePrivate(root, mode: 0o700, type: S_IFDIR)
        // Directory enumeration can expand macOS path aliases such as /var to /private/var.
        guard let resolved = realpath(root.path, nil) else { throw CreationMismatch() }
        let path = String(cString: resolved)
        free(resolved)
        let resolvedRoot = URL(fileURLWithPath: path, isDirectory: true)
        let prefix = path + "/"
        var readFailed = false
        guard let entries = fs.enumerator(at: resolvedRoot, includingPropertiesForKeys: nil, errorHandler: { _, _ in
            readFailed = true
            return false
        }) else { throw CreationMismatch() }
        var stamps: [FileStamp] = []
        for case let url as URL in entries {
            var info = stat()
            guard url.path.hasPrefix(prefix), lstat(url.path, &info) == 0 else { throw CreationMismatch() }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR { continue }
            guard kind == S_IFREG, info.st_nlink == 1 else { throw CreationMismatch() }
            stamps.append(FileStamp(String(url.path.dropFirst(prefix.count)), info))
        }
        guard !readFailed else { throw CreationMismatch() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(stamps.sorted { $0.path < $1.path })
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func collect(_ context: RedmineContext) throws -> String {
        try [database(context), attachments(context), settings(context)].joined(separator: ":")
    }
}

public struct RedmineSaveStatus: Codable, Sendable {
    public internal(set) var lastSuccessAt: Date?
    var lastSuccessStartedAt: Date?
    // Only needed when publication succeeded but the separate baseline write failed.
    var pendingBaseline: RedmineBackupBaseline?
    public internal(set) var lastFailureAt: Date?
    public internal(set) var lastFailureReason: String?
    public internal(set) var lastResult: RedmineSaveResult?
    package var recovery: RedmineRecovery?
    package var recoveryCause: RedmineRecoveryCause?
    package var causeCode: RedmineBackupCause?
    package var cleanupCause: RedmineBackupCause?
    public internal(set) var pruning: RedminePruningReport?
    var creationID: UUID
    package var siteCreationID: UUID { creationID }
    var stoppedGeneration: UUID?
    var stoppedFingerprint: String?
    var lastWebStoppedAt: Date?

    mutating func recordDiagnostics(_ run: RedmineRunRecorder) {
        recovery = run.recovery
        recoveryCause = run.recoveryCause
        causeCode = run.causeCode
        cleanupCause = run.cleanupCause
    }

    public var mayHaveUnsavedChangesAtStop: Bool {
        (lastWebStoppedAt ?? .distantPast) > (lastSuccessAt ?? .distantPast)
    }

    static func read(_ context: RedmineContext) throws -> Self {
        let file = url(context)
        if entryIsMissing(file) { return Self(creationID: context.creationId) }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let status = try redmineBackupJSON(Self.self, from: file)
        guard status.creationID == context.creationId else { throw CreationMismatch() }
        return status
    }

    func write(_ context: RedmineContext) throws {
        try writeRedminePrivate(JSONEncoder().encode(self), to: Self.url(context))
    }

    private static func url(_ context: RedmineContext) -> URL {
        context.files.state.appending(path: "save-status.json")
    }
}

enum RedmineSaveProgress {
    case checking, saving, publishing
}

public enum RedmineQuitSaveState: Sendable {
    case checking, waiting, saving, publishing
    case skippedStopped, skippedDatabaseOnly, skippedTrial, skippedUnmanaged
    case completed(RedmineSaveResult)
    case failed(String, RedmineSaveResult?)
}

extension RedmineSaveResult {
    // Quit always captures a running site, even when it reuses an archive.
    var quitIssue: String? {
        var issues: [String] = []
        if !published || publicationError != nil {
            issues.append(coreText("redmine.save-publication-failed", publicationError ?? coreText("redmine.backup-cause-unknown")))
        }
        if recovery != .confirmed {
            issues.append(coreText("redmine.quit-recovery", coreText((recoveryCause ?? .unknown).rawValue)))
        }
        if let cleanupCause { issues.append(coreText("redmine.quit-cleanup", coreText(cleanupCause.rawValue))) }
        return issues.isEmpty ? nil : issues.joined(separator: "\n")
    }
}

extension LocalStack {
    // A readable registry remains authoritative. During a shared-folder outage
    // use only installations previously verified against this local workspace.
    func redmineQuitCandidates(skipped: (String, String, RedmineQuitSaveState) -> Void = { _, _, _ in }) throws -> [(id: String, name: String)] {
        let settings = try readLocalSettings()
        let parent = layout.root.appending(path: "redmine")
        if entryIsMissing(parent) { return [] }
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        let identity = redmineOnly && !entryIsMissing(settings.sharedRoot) ? try FolderIdentity(settings.sharedRoot) : nil
        let registered: [String: Site]?
        if entryIsMissing(settings.sharedRoot) || entryIsMissing(settings.sites) {
            registered = nil
        } else {
            registered = Dictionary(uniqueKeysWithValues: try redmineSites(in: settings).map { ($0.id, $0) })
        }
        return try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { folder in
                let id = folder.lastPathComponent
                if id.hasPrefix(".") { return nil }
                var info = stat()
                guard lstat(folder.path, &info) == 0 else { throw CreationMismatch() }
                if info.st_mode & S_IFMT == S_IFREG { return nil }
                let name = registered?[id]?.name ?? id
                func skip(_ reason: RedmineQuitSaveState) -> (String, String)? {
                    skipped(id, name, reason)
                    return nil
                }
                guard info.st_mode & S_IFMT == S_IFDIR else { return (id, name) }
                let files = Layout(root: folder)
                guard !entryIsMissing(files.state.appending(path: "install.json")) else { return skip(.skippedUnmanaged) }
                let context = try? redmineShutdownContext(id, localSettings: settings)
                if let context, (try? context.unregistrationStatus()) != nil { return skip(.skippedUnmanaged) }
                func mismatch(_ key: String, stopped: RedmineQuitSaveState = .skippedStopped) -> (String, String)? {
                    if let context, (try? supervisorProcesses(context).isEmpty) == true,
                       (try? databaseOperationIsActive(context.supervisorLock)) == false,
                       context.startupRetry == nil,
                       RedmineService.allCases.allSatisfy({ redmineChildIsStopped($0, context: context) }) {
                        return skip(stopped)
                    }
                    return skip(.failed(coreText(key), nil))
                }
                // A damaged journal cannot establish that the registered trial is ours.
                guard let journal = try? RedmineContext.readLocalJournal(files) else { return (id, name) }
                let row = registered?[id]
                if journal.testSite == true || (row?.redmineTrial != nil && row?.creationId == journal.creationId) {
                    return skip(.skippedTrial)
                }
                if journal.stage != .complete { return skip(.skippedUnmanaged) }
                if let identity, journal.sharedRoot != settings.sharedRoot || journal.sharedIdentity != identity {
                    return mismatch("redmine.backup-folder-changed")
                }
                if registered != nil && row == nil { return mismatch("redmine.backup-registration-missing", stopped: .skippedUnmanaged) }
                if let row, row.creationId != journal.creationId { return mismatch("redmine.backup-registration-changed") }
                return (id, name)
            }
    }

    @discardableResult
    func saveRedmineForQuit(cancellation: RedmineSaveCancellation? = nil,
                            reporter: RedmineShutdownReporter? = nil, progress: (ShutdownProgress) -> Void) throws -> [(id: String, name: String, result: RedmineSaveResult)] {
        var failures: [String] = []
        func skipped(_ id: String, _ name: String, _ reason: RedmineQuitSaveState) {
            progress(.redmine(id, name, reason))
            if case .failed(let message, _) = reason {
                failures.append(name + " — " + message)
                return
            }
            guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { return }
            let log = Logger(subsystem: "org.localredmineserver.app", category: "quit")
            log.notice("Skipped quit backup for \(id, privacy: .public): \(String(describing: reason), privacy: .public)")
        }
        let sites = try locked(cancellation: cancellation, waiting: { reporter?.waiting(.waitRoot) }) {
            try redmineQuitCandidates(skipped: skipped)
        }
        var completed: [(String, String, RedmineSaveResult)] = []
        for site in sites { progress(.redmine(site.id, site.name, .checking)) }
        for site in sites {
            if cancellation?.requested == true { throw RedmineBackupCause.cancelled.error }
            func update(_ state: RedmineQuitSaveState) { progress(.redmine(site.id, site.name, state)) }
            do {
                let result = try saveRedmine(id: site.id, quitting: true, quitRequestedAt: reporter?.quitRequestedAt,
                                             cancellation: cancellation, reporter: reporter?.site(site.id)) { phase in
                    switch phase {
                    case .checking: update(.waiting)
                    case .saving: update(.saving)
                    case .publishing: update(.publishing)
                    }
                }
                if let reason = result.quitIssue {
                    failures.append(site.name + " — " + reason)
                    update(.failed(reason, result))
                } else {
                    completed.append((site.id, site.name, result))
                    update(.completed(result))
                }
            } catch let skip as RedmineAutomaticSaveSkipped {
                skipped(site.id, site.name, skip.reason)
            } catch {
                let reason = redacted(error.localizedDescription)
                failures.append(site.name + " — " + reason)
                update(.failed(reason, nil))
            }
        }
        if cancellation?.requested == true { throw RedmineBackupCause.cancelled.error }
        if !failures.isEmpty { throw LocalWebError(failures.joined(separator: "\n")) }
        return completed
    }
}
