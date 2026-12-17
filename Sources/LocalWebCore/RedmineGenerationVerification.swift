import Darwin
import Foundation

public enum RedmineGenerationSource: String, Codable, CaseIterable, Sendable {
    case pending, retained, shared, legacy

    public var label: String { coreText("verify.source." + rawValue) }
    fileprivate var local: Bool { self == .pending || self == .retained }

    fileprivate func base(_ store: RedmineGenerationStore) -> URL {
        switch self {
        case .pending: store.pending
        case .retained: store.retained
        case .shared: store.shared
        case .legacy: store.legacy
        }
    }
}

public struct RedmineGenerationCopy: Hashable, Sendable {
    public let generation: UUID
    public let source: RedmineGenerationSource

    public init(generation: UUID, source: RedmineGenerationSource) {
        self.generation = generation
        self.source = source
    }
}

public struct RedmineGenerationListing: Sendable {
    public internal(set) var copies: [RedmineGenerationCopy] = []
    public internal(set) var unreadable: [RedmineGenerationSource] = []
}

public struct RedmineGenerationVerification: Codable, Sendable, Equatable {
    public enum Code: String, Codable, Error {
        case passed, missingReceipt, missingArchive, missingContent, unreadable
        case identityMismatch, sizeMismatch, sha256Mismatch, invalidStructure, invalidSQL
        case unsupportedFormat, insufficientSpace, changed, pruning, pruned, cancelled, internalError
    }

    public enum Check: String, Codable, CaseIterable, Sendable {
        case registration, receipt, archive, structure, manifest, payloads, expansion, contentDigest, sql
        case attachmentReferences, rowCounts, cipherKey, restore

        var label: String { coreText("verify.check." + rawValue) }
    }

    public let site: String
    public let generation: UUID
    public let source: RedmineGenerationSource
    public internal(set) var code: Code = .internalError
    public internal(set) var stage: Check = .registration
    public internal(set) var checked: [Check] = []
    public internal(set) var unchecked = Check.allCases
    public internal(set) var warnings: [String] = []

    public var summary: String {
        func list(_ items: [Check]) -> String {
            items.isEmpty ? "—" : items.map(\.label).joined(separator: Localization.listSeparator)
        }
        return (["\(site) · \(generation) · \(source.label)",
                 coreText("verify.code." + code.rawValue), coreText("verify.stage", stage.label),
                 coreText("verify.checked", list(checked)), coreText("verify.unchecked", list(unchecked))]
                + warnings + [coreText("verify.limits")]).joined(separator: "\n")
    }
}

extension LocalStack {
    private func verificationStore(_ id: String, creationID: UUID?, local: Bool) throws -> RedmineGenerationStore {
        let settings = try dashboardLocalSettings()
        let context: RedmineContext
        // Only the dashboard supplies a selected installation identity. Keep the CLI checks unchanged.
        let access = local && redmineOnly && creationID != nil ? dashboardRegistration(settings).0 : nil
        if access == .noRegistry || access == .denied || access == .missing {
            context = try dashboardInstallation(id, settings: settings)
        } else if local && entryIsMissing(settings.sharedRoot) {
            // Offline, require an installation journal bound to this workspace and Data Folder.
            guard let offline = try redmineShutdownContext(id) else { throw CreationMismatch() }
            let journal = try RedmineContext.readLocalJournal(offline.files)
            guard journal.sharedRoot == settings.sharedRoot, journal.testSite != true else { throw CreationMismatch() }
            context = offline
        } else {
            if redmineOnly { try ProductRoot.validate(settings.sharedRoot) }
            try requireRealDirectory(settings.sharedRoot)
            try requireRegularFile(settings.sites)
            context = try redmineContext(id, settings: settings)
            if redmineOnly, creationID != nil, !entryIsMissing(context.journalFile) {
                let journal = try RedmineContext.readLocalJournal(context.files)
                try journal.verifyLocalWorkspace(context)
                // Inspection checks the selected copy and registration, without
                // adopting this directory for startup, publication or restore.
                guard journal.sharedRoot == settings.sharedRoot else { throw CreationMismatch() }
            }
        }
        guard context.site.redmineTrial == nil, creationID == nil || creationID == context.creationId else {
            throw RedmineGenerationVerification.Code.identityMismatch
        }
        return RedmineGenerationStore(context: context)
    }

    // Enumerate names independently of restore eligibility. In particular a current receipt
    // must never shadow an older copy, and a malformed receipt must not hide its payload.
    public func redmineGenerationCopies(id: String, creationID: UUID? = nil) throws -> RedmineGenerationListing {
        let store = try verificationStore(id, creationID: creationID, local: true)
        var result = RedmineGenerationListing()
        let suffixes = [".json", ".redmine.tar.gz", ".pruned.json", ".redmine.tar.gz.pruning", ".lws"]
        let hasRegistry = dashboardRegistration(store.context.settings).0.hasRegistry
        for source in RedmineGenerationSource.allCases {
            let base = source.base(store)
            if !source.local && !hasRegistry {
                result.unreadable.append(source)
                continue
            }
            if entryIsMissing(base) { continue }
            do {
                _ = try VerificationFile(base, local: source.local, directory: true)
                let names = try fs.contentsOfDirectory(atPath: base.path)
                let ids = Set(names.compactMap { name -> UUID? in
                    guard let uuid = UUID(uuidString: String(name.prefix(36))),
                          name.hasPrefix(uuid.uuidString),
                          source.local ? name == uuid.uuidString : suffixes.contains(String(name.dropFirst(36))) else { return nil }
                    return uuid
                })
                result.copies += ids.sorted { $0.uuidString < $1.uuidString }.map { .init(generation: $0, source: source) }
            } catch { result.unreadable.append(source) }
        }
        return result
    }

    public func verifyRedmineGeneration(id: String, generation: UUID, source: RedmineGenerationSource,
                                        creationID: UUID? = nil, cancellation: RedmineImportCancellation = .init(),
                                        reporter: RedmineRestoreReporter? = nil) -> RedmineGenerationVerification {
        let inspection = GenerationInspection(site: id, generation: generation, source: source, cancellation: cancellation)
        return inspection.run(reporter: reporter) {
            try verificationStore(id, creationID: creationID, local: source.local)
        }
    }
}

// Pin the opened file during the copy. Compare a fresh open by name as well as the
// bytes of small records, so atomic replacement and in-place edits both invalidate it.
private struct VerificationFile {
    let handle: FileHandle
    let info: stat

    init(_ url: URL, local: Bool, directory: Bool = false) throws {
        let path = url.path
        let physical = ["/tmp/", "/var/"].contains(where: path.hasPrefix) ? "/private" + path : path
        let fd = open(physical, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var value = stat()
        guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              value.st_size >= 0, !local || (value.st_uid == geteuid() &&
                value.st_mode & 0o577 == (directory ? 0o500 : 0o400)) else {
            throw RedmineGenerationVerification.Code.unreadable
        }
        info = value
    }

    func metadata() throws -> Data {
        guard info.st_size <= RedmineArchive.metadataLimit else { throw RedmineGenerationVerification.Code.invalidStructure }
        let bytes = try handle.read(upToCount: Int(RedmineArchive.metadataLimit) + 1) ?? Data()
        guard bytes.count == info.st_size else { throw RedmineGenerationVerification.Code.changed }
        return bytes
    }

    func matches(_ other: Self) -> Bool {
        info.st_dev == other.info.st_dev && info.st_ino == other.info.st_ino &&
        info.st_size == other.info.st_size && info.st_mtimespec.tv_sec == other.info.st_mtimespec.tv_sec &&
        info.st_mtimespec.tv_nsec == other.info.st_mtimespec.tv_nsec &&
        info.st_ctimespec.tv_sec == other.info.st_ctimespec.tv_sec &&
        info.st_ctimespec.tv_nsec == other.info.st_ctimespec.tv_nsec
    }
}

private struct VerificationSnapshot {
    let parent: VerificationFile
    let receipt: VerificationFile
    let bytes: Data
    let record: RedmineGenerationReceipt
    let archive: VerificationFile

    init(_ store: RedmineGenerationStore, id: UUID, source: RedmineGenerationSource,
         verifiedReceipt: () -> Void = {}) throws {
        typealias Code = RedmineGenerationVerification.Code
        let base = source.base(store)
        let folder = source.local ? base.appending(path: id.uuidString) : base
        let metadata = store.metadata(folder, id)
        let payload = store.archive(folder, id)
        do {
            parent = try VerificationFile(folder, local: source.local, directory: true)
            if source.local {
                for directory in [store.local, base] { _ = try VerificationFile(directory, local: true, directory: true) }
            }
            if entryIsMissing(metadata), entryIsMissing(payload) {
                let other = !entryIsMissing(folder.appending(path: "\(id).lws"))
                if other || (source.local && (!entryIsMissing(folder.appending(path: "generation.lws")) ||
                    (RedmineImportInput.archives + ["SHA256SUMS"]).allSatisfy({ !entryIsMissing(folder.appending(path: $0)) }))) {
                    throw Code.unsupportedFormat
                }
            }
            receipt = try VerificationFile(metadata, local: source.local)
            bytes = try receipt.metadata()
        } catch POSIXError.ENOENT { throw Code.missingReceipt }
        try GenerationInspection.checkFormat(bytes)
        record = try JSONDecoder().decode(RedmineGenerationReceipt.self, from: bytes)
        try record.generation.verify(store.context, id: id)
        try GenerationInspection.checkSize(record.archive)
        let marker = store.pruneMarker(id, in: folder)
        let pruning = store.pruningArchive(id, in: folder)
        if !entryIsMissing(marker) {
            let data = try VerificationFile(marker, local: source.local).metadata()
            try store.validate(JSONDecoder().decode(RedminePruneMarker.self, from: data), for: record)
            throw entryIsMissing(payload) && entryIsMissing(pruning) ? Code.pruned : Code.pruning
        }
        if !entryIsMissing(pruning) { throw Code.pruning }
        verifiedReceipt()
        do { archive = try VerificationFile(payload, local: source.local) }
        catch POSIXError.ENOENT { throw Code.missingArchive }
    }

    func matches(_ other: Self) -> Bool {
        parent.info.st_dev == other.parent.info.st_dev && parent.info.st_ino == other.parent.info.st_ino &&
            receipt.matches(other.receipt) && bytes == other.bytes && archive.matches(other.archive)
    }
}

// Per-operation state, confined to the synchronous worker. The restore decoder calls
// these optional checkpoints only during inspection. It still performs all its checks.
final class GenerationInspection {
    typealias Report = RedmineGenerationVerification
    typealias Code = Report.Code
    private var result: Report
    private let cancellation: RedmineImportCancellation
    private var scratch: RedmineWork?

    #if DEBUG
    @TaskLocal static var availableBytes: (@Sendable (URL) -> UInt64)?
    @TaskLocal static var beforeRemoval: (@Sendable (URL) throws -> Void)?
    @TaskLocal static var copying: (@Sendable () -> Void)?
    #endif

    init(site: String, generation: UUID, source: RedmineGenerationSource, cancellation: RedmineImportCancellation) {
        result = Report(site: site, generation: generation, source: source)
        self.cancellation = cancellation
    }

    func complete(_ check: Report.Check, next: Report.Check) {
        result.checked.append(check)
        result.unchecked.removeAll { $0 == check }
        result.stage = next
    }

    func reserve(_ bytes: UInt64, entries: Int = 1) throws {
        if cancellation.requested { throw Code.cancelled }
        guard let work = scratch?.url else { throw Code.internalError }
        let available: UInt64
        #if DEBUG
        if let injected = Self.availableBytes { available = injected(work) }
        else { available = try freeBytes(work) }
        #else
        available = try freeBytes(work)
        #endif
        // Both terms are bounded by the archive reader (16 GiB and 250,000 entries).
        guard available >= bytes + UInt64(entries) * 8192 + 16 * 1024 * 1024 else { throw Code.insufficientSpace }
    }

    private func freeBytes(_ work: URL) throws -> UInt64 {
        guard let bytes = try fs.attributesOfFileSystem(forPath: work.path)[.systemFreeSize] as? NSNumber else {
            throw Code.internalError
        }
        return bytes.uint64Value
    }

    func preflight(_ file: URL, required: Set<String>? = nil) throws {
        let inventory = try RedmineArchive.scan(file) { [cancellation] in cancellation.requested }
        if let required {
            guard required.isSubset(of: inventory.files) else { throw Code.missingContent }
            guard inventory.files == required else { throw Code.invalidStructure }
        }
        try reserve(inventory.bytes, entries: inventory.entries)
    }

    func checkFormat(at file: URL) throws {
        _ = try RedmineArchive.regularSize(file, limit: RedmineArchive.metadataLimit)
        try Self.checkFormat(Data(contentsOf: file))
    }

    fileprivate static func checkFormat(_ data: Data) throws {
        struct Header: Decodable {
            struct Format: Decodable { let format: String; let version: Int }
            let generation: Format
        }
        if (try? JSONDecoder().decode(SiteBackupRecord.self, from: data)) != nil { throw Code.unsupportedFormat }
        let format = try JSONDecoder().decode(Header.self, from: data).generation
        guard format.format == RedmineGeneration.formatName, format.version == RedmineGeneration.formatVersion else {
            throw Code.unsupportedFormat
        }
    }

    func check(_ manifest: RedmineBackupManifest, against receipt: RedmineGenerationReceipt) throws {
        guard manifest.generation == receipt.generation else { throw Code.identityMismatch }
        guard RedmineBackupManifest.members.isSubset(of: manifest.files.keys) else { throw Code.missingContent }
        for digest in manifest.files.values { try Self.checkSize(digest) }
        if manifest.contentDigest == nil { result.warnings.append(coreText("verify.noDigest")) }
    }

    static func checkSize(_ payload: RedminePayload, file: URL? = nil) throws {
        guard payload.size > 0, payload.size <= RedmineArchive.limit else { throw Code.sizeMismatch }
        if let file, try RedmineArchive.regularSize(file) != payload.size { throw Code.sizeMismatch }
        guard payload.valid else { throw Code.sha256Mismatch }
    }

    func run(reporter: RedmineRestoreReporter?, store: () throws -> RedmineGenerationStore) -> Report {
        let trace = RestoreTrace(reporter)
        trace.start(.checkGeneration, plan: RestoreStep.verification)
        do {
            if cancellation.requested { throw Code.cancelled }
            let initial = try store()
            let stack = LocalStack(home: initial.context.home)
            if entryIsMissing(initial.context.restoreJournal) {
                _ = stack.cleanupRedmineWork(id: result.site, creationID: initial.context.creationId)
            }
            complete(.registration, next: .receipt)
            let id = result.generation, source = result.source
            let snapshot = try VerificationSnapshot(initial, id: id, source: source) {
                complete(.receipt, next: .archive)
            }
            let record = snapshot.record, archive = snapshot.archive
            guard archive.info.st_size == record.archive.size else { throw Code.sizeMismatch }
            func unchanged() -> Bool {
                guard let current = try? store(), current.context.creationId == initial.context.creationId,
                      current.context.database == initial.context.database,
                      current.context.settings.sharedRoot == initial.context.settings.sharedRoot,
                      let fresh = try? VerificationSnapshot(current, id: id, source: source) else { return false }
                return snapshot.matches(fresh)
            }
            guard !mampFoldersOverlap(stack.layout.staging, initial.context.settings.sharedRoot) else { throw Code.internalError }
            let lease = try RedmineWork.create(initial.context, kind: .verify, generation: id)
            scratch = lease
            let work = lease.url
            trace.begin(.verifyBackup)
            try reserve(record.archive.size)
            let copy = work.appending(path: "generation.tar.gz")
            do {
                trace.update(.copy)
                try RedmineArchive.copy(archive.handle, size: record.archive.size, to: copy, limit: record.archive.size,
                                        trace: trace) {
                    #if DEBUG
                    Self.copying?()
                    #endif
                    return self.cancellation.requested
                }
                guard unchanged() else { throw Code.changed }
                let contents = try RedmineBackupManifest.decodeVerifiedContents(record, archive: copy, work: work,
                    trace: trace, inspection: self) { [cancellation] in cancellation.requested }
                result.stage = .sql
                trace.begin(.checkData)
                trace.update(.scan)
                _ = try RedmineImportSQL.scanGeneration(contents.sql, trace: trace) { cancellation.requested }
                complete(.sql, next: .sql)
                result.code = .passed
            } catch { result.code = classify(error) }
            if !unchanged() { result.code = .changed }
        } catch { result.code = classify(error) }
        if cancellation.requested { result.code = .cancelled }
        if let scratch {
            if result.code != .passed { trace.preserveFailureLocation() }
            trace.begin(.cleanUp)
            do {
                #if DEBUG
                try Self.beforeRemoval?(scratch.url)
                #endif
                try scratch.remove()
                if cancellation.requested { result.code = .cancelled }
            } catch {
                result.code = .internalError
                result.warnings.append(scratch.warning(error))
            }
        }
        trace.finish(result.code == .passed ? nil : .verification)
        if result.code == .unsupportedFormat { result.warnings.append(coreText("verify.otherFormats")) }
        return result
    }

    private func classify(_ error: Error) -> Code {
        if let code = error as? Code { return code }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENOSPC, .EDQUOT: return .insufficientSpace
            case .EACCES, .EPERM, .ELOOP, .ENOTDIR, .EIO: return .unreadable
            default: return .internalError
            }
        }
        if let cocoa = error as? CocoaError {
            if cocoa.code == .fileWriteOutOfSpace { return .insufficientSpace }
            if let cause = cocoa.userInfo[NSUnderlyingErrorKey] as? Error { return classify(cause) }
            return cocoa.code.rawValue < 512 ? .unreadable : .internalError
        }
        if error is CreationMismatch { return .identityMismatch }
        if result.stage == .registration { return .unreadable }
        if result.stage == .sql { return .invalidSQL }
        if let failure = error as? LocalWebError, case .localized(let key, _) = failure.message {
            switch key {
            case "redmine.archive-missing": return .missingArchive
            case "redmine.archive-unreadable": return .unreadable
            case "redmine.backup-no-space": return .insufficientSpace
            case "redmine.backup-integrity-mismatch": return .sha256Mismatch
            case "redmine.backup-identity-mismatch": return .identityMismatch
            case "generations.dump-missing-its-completion-line": return .invalidSQL
            default: return .invalidStructure
            }
        }
        return error is DecodingError ? .invalidStructure : .internalError
    }
}
