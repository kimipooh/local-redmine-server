import CryptoKit
import Darwin
import Foundation
import zlib

package struct RedmineArchiveMeasurement: Codable, Sendable {
    package let actual, limit: UInt64

    package static func from(_ error: Error) -> Self? {
        (error as? LocalWebError)?.measurement
    }
}

// Only these codes may cross the history/log boundary. Never use arbitrary
// localized keys, command output or filesystem paths as diagnostic codes.
package enum RedmineBackupCause: String, Codable, Sendable, CaseIterable {
    case missing = "redmine.archive-missing"
    case unreadable = "redmine.archive-unreadable"
    case damaged = "redmine.invalid-archive"
    case size = "redmine.archive-size-limit"
    case count = "redmine.archive-count-limit"
    case space = "redmine.backup-no-space"
    case creation = "redmine.archive-creation-failed"
    case interrupted = "redmine.backup-interrupted"
    case cancelled = "redmine.backup-cancelled"
    case timeout = "redmine.backup-timeout"
    case supervisorGone = "redmine.backup-supervisor-gone"
    case stateChanged = "redmine.backup-maintenance-unavailable"
    case dump = "redmine.database-dump-failed"
    case compression = "redmine.database-compression-failed"
    case unknown = "redmine.backup-cause-unknown"

    var error: LocalWebError { LocalWebError(StoredMessage(rawValue)) }
    var interruptedSave: Bool { self == .interrupted || self == .cancelled }

    package static func classify(_ error: Error) -> Self {
        if let ownership = error as? RedmineOwnershipFailure, ownership.timedOut { return .timeout }
        if let failure = error as? LocalWebError, case .localized(let key, _) = failure.message {
            if key == "redmine.database-dump-detail" { return .dump }
            return Self(rawValue: key) ?? .unknown
        }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENOENT: return .missing
            case .ENOSPC, .EDQUOT: return .space
            case .EACCES, .EPERM, .EIO, .EROFS, .ENOTDIR: return .unreadable
            default: return .unknown
            }
        }
        if let cocoa = error as? CocoaError {
            switch cocoa.code {
            case .fileWriteOutOfSpace: return .space
            case .fileReadNoSuchFile, .fileNoSuchFile: return .missing
            case .fileReadNoPermission, .fileReadUnknown, .fileWriteNoPermission: return .unreadable
            default:
                if let cause = cocoa.userInfo[NSUnderlyingErrorKey] as? POSIXError { return classify(cause) }
            }
        }
        return .unknown
    }

    static func io(_ code: Int32) -> LocalWebError {
        classify(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)).error
    }
}

extension CommandResult {
    func checkBackupInterruption() throws {
        if cancelled { throw RedmineBackupCause.cancelled.error }
        if timedOut { throw RedmineBackupCause.timeout.error }
        if signal != nil { throw RedmineBackupCause.interrupted.error }
        if let ioError { throw RedmineBackupCause.io(ioError) }
    }

    func checkBackupCommand(_ fallback: RedmineBackupCause = .unknown) throws {
        if fallback == .dump, !cancelled, !timedOut, signal == nil, let ioError,
           RedmineBackupCause.classify(POSIXError(POSIXErrorCode(rawValue: ioError) ?? .EIO)) == .unknown {
            throw LocalWebError(StoredMessage("redmine.database-dump-detail", String(cString: strerror(ioError))))
        }
        try checkBackupInterruption()
        if !ok {
            // LC_ALL=C. Do not forward stderr (it can contain private names).
            if text.contains("No space left on device") || text.contains("Disk quota exceeded") {
                throw RedmineBackupCause.space.error
            }
            throw fallback.error
        }
    }
}

// The writer uses restricted USTAR, and the reader also accepts GNU tar. Extraction never
// delegates path handling, link creation or metadata restoration to tar.
enum RedmineArchive {
    static let limit: UInt64 = 16 * 1024 * 1024 * 1024
    static let metadataLimit: UInt64 = 256 * 1024
    static let entryLimit = 250_000

    static func checkSize(_ value: UInt64, limit: UInt64) throws {
        guard value > limit else { return }
        func bytes(_ n: UInt64) -> String {
            let exact = "\(n) B"
            guard n >= 1024 else { return exact }
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .binary)
            return "\(formatted) (\(exact))"
        }
        throw LocalWebError(StoredMessage(RedmineBackupCause.size.rawValue, bytes(value), bytes(limit)),
                            measurement: .init(actual: value, limit: limit))
    }

    static func checkCount(_ count: Int, limit: Int) throws {
        if count > limit {
            throw LocalWebError(StoredMessage(RedmineBackupCause.count.rawValue, String(count), String(limit)),
                                measurement: .init(actual: UInt64(clamping: count), limit: UInt64(clamping: limit)))
        }
    }

    private static let zero = Data(repeating: 0, count: 512)
    private static let invalid = LocalWebError(StoredMessage("redmine.invalid-archive"))

    static func pack(_ members: [String], in folder: URL, to file: URL,
                     cancelled: @escaping () -> Bool = { false }) throws {
        // bsdtar pads gzip written to stdout with a raw tape block. A direct
        // regular-file destination produces exactly one gzip member.
        try newFile(file).close()
        let result = command(URL(fileURLWithPath: "/usr/bin/tar"),
                             ["-czf", file.path, "--format", "ustar", "--no-mac-metadata", "--no-xattrs",
                              "--no-acls", "--no-fflags", "-C", folder.path, "--"] + members,
                             timeout: 3600, cancelled: cancelled)
        try result.checkBackupCommand(.creation)
    }

    static func attachmentFiles(in root: URL, entryLimit: Int = entryLimit, cancelled: () -> Bool = { false }) throws -> Set<String> {
        // FileManager can expand /tmp or /var while enumerating. Establish
        // the physical prefix only after rejecting a symlink at the root.
        try requireRealDirectory(root)
        guard let resolved = realpath(root.path, nil) else { throw RedmineBackupCause.io(errno) }
        let physical = String(cString: resolved)
        free(resolved)
        let prefix = physical + "/"
        var readFailure: Error?
        guard let entries = fs.enumerator(at: URL(fileURLWithPath: physical, isDirectory: true), includingPropertiesForKeys: nil, errorHandler: { _, error in
            readFailure = error
            return false
        }) else { throw RedmineBackupCause.unreadable.error }
        var files = Set<String>()
        var count = 0
        for case let url as URL in entries {
            var info = stat()
            count += 1
            // The source limit is strict (< 250,000), as in the original writer.
            try checkCount(count, limit: entryLimit - 1)
            if cancelled() { throw RedmineBackupCause.cancelled.error }
            guard url.path.hasPrefix(prefix) else { throw invalid }
            guard lstat(url.path, &info) == 0 else { throw RedmineBackupCause.io(errno) }
            let type = info.st_mode & S_IFMT
            let path = String(url.path.dropFirst(prefix.count))
            guard try memberPath(path, directory: type == S_IFDIR) == path else { throw invalid }
            if type == S_IFDIR { continue }
            guard type == S_IFREG, info.st_nlink == 1 else { throw invalid }
            files.insert(path)
        }
        if let readFailure { throw RedmineBackupCause.classify(readFailure).error }
        return files
    }

    static func memberPath(_ name: String, directory: Bool) throws -> String {
        var name = name
        if name.hasPrefix("./") { name.removeFirst(2) }
        if directory && name.hasSuffix("/") { name.removeLast() }
        guard !name.contains("\\"), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              name.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw invalid }
        return name
    }

    static func unpack(_ archive: URL, into folder: URL, limit: UInt64 = limit,
                       trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool = { false }) throws -> Set<String> {
        try requireRealDirectory(folder)
        guard try fs.contentsOfDirectory(atPath: folder.path).isEmpty else { throw invalid }
        return try scan(archive, into: folder, limit: limit, trace: trace, cancelled: cancelled).files
    }

    struct Inventory {
        var files = Set<String>()
        var entries = 0
        var bytes: UInt64 = 0
        var selected: Data?
    }

    static func scan(_ archive: URL, into folder: URL? = nil, selecting: String? = nil,
                     limit: UInt64 = limit, entryLimit: Int = entryLimit, trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool = { false }) throws -> Inventory {
        var entries: [String: String] = [:]
        var inventory = Inventory()
        var rootEntry = false
        var longName: String?
        try readGzip(archive, limit: limit, trace: trace, cancelled: cancelled) { reader in
            while true {
                let header = try reader.exact(512)
                if header == zero {
                    guard longName == nil, try reader.exact(512) == zero else { throw invalid }
                    while let padding = try reader.next(512) {
                        guard padding == zero else { throw invalid }
                    }
                    break
                }
                try checkCount(entries.count + 1, limit: entryLimit)
                let bytes = Array(header)
                let magic = Array(bytes[257..<265])
                let gnu = magic == [117, 115, 116, 97, 114, 32, 32, 0]
                guard gnu || magic == [117, 115, 116, 97, 114, 0, 48, 48],
                      octal(bytes[148..<156]) == bytes.enumerated().reduce(0, {
                          $0 + (148..<156 ~= $1.offset ? 32 : UInt64($1.element))
                      }),
                      let size = octal(bytes[124..<136]),
                      let name = field(bytes[0..<100]), let prefix = gnu ? "" : field(bytes[345..<500]),
                      bytes[157..<257].allSatisfy({ $0 == 0 }) else { throw invalid }
                try checkSize(size, limit: limit)
                let padding = Int((512 - size % 512) % 512)
                if gnu && bytes[156] == 76 {
                    guard longName == nil, name == "././@LongLink", (2...4096).contains(size),
                          let expanded = try field(Array(reader.exact(Int(size)))[...]), !expanded.isEmpty else { throw invalid }
                    longName = expanded
                } else {
                    let isDirectory = bytes[156] == 53
                    guard isDirectory ? size == 0 : (bytes[156] == 0 || bytes[156] == 48) else { throw invalid }
                    let rawPath = longName ?? (prefix.isEmpty ? name : prefix + "/" + name)
                    longName = nil
                    if isDirectory && (rawPath == "." || rawPath == "./") {
                        guard !rootEntry else { throw invalid }
                        rootEntry = true
                        continue
                    }
                    let path = try memberPath(rawPath, directory: isDirectory)
                    let key = path.precomposedStringWithCanonicalMapping.lowercased()
                    if let index = path.lastIndex(of: "/") {
                        let parent = String(path[..<index])
                        let parentKey = parent.precomposedStringWithCanonicalMapping.lowercased()
                        guard entries[parentKey] == parent + "/" else { throw invalid }
                    }
                    guard entries.updateValue(isDirectory ? path + "/" : path, forKey: key) == nil else { throw invalid }
                    if isDirectory {
                        if let folder {
                            try fs.createDirectory(at: folder.appending(path: path), withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
                        }
                    } else {
                        inventory.files.insert(path)
                        inventory.bytes += size
                        if let folder {
                            let output = try newFile(folder.appending(path: path))
                            defer { try? output.close() }
                            try reader.copy(size, to: output)
                        } else if path == selecting, size <= metadataLimit {
                            inventory.selected = try reader.exact(Int(size))
                        } else {
                            try reader.skip(size)
                        }
                    }
                }
                guard try reader.exact(padding).allSatisfy({ $0 == 0 }) else { throw invalid }
            }
        }
        inventory.entries = entries.count
        return inventory
    }

    static func readSQL(_ archive: URL, trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool,
                        line: (Data) throws -> Void) throws -> UInt64 {
        var size: UInt64 = 0
        try readGzip(archive, limit: limit, trace: trace, cancelled: cancelled) { reader in
            size = try sqlLines(next: { try reader.next(64 * 1024) }, line: line)
        }
        return size
    }

    static func readExpandedSQL(_ file: URL, trace: RestoreTrace? = nil, cancelled: () -> Bool,
                                line: (Data) throws -> Void) throws -> UInt64 {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var info = stat()
        let size = trace != nil && fstat(input.fileDescriptor, &info) == 0 ? UInt64(max(0, info.st_size)) : 0
        return try sqlLines(trace: trace, size: size, next: {
            guard !cancelled() else { throw LocalWebError(StoredMessage("redmine.import.cancelled")) }
            return try input.read(upToCount: 64 * 1024)
        }, line: line)
    }

    private static func sqlLines(trace: RestoreTrace? = nil, size: UInt64 = 0, next: () throws -> Data?, line: (Data) throws -> Void) throws -> UInt64 {
        var total: UInt64 = 0
        var pending = Data()
        while let chunk = try next(), !chunk.isEmpty {
            total += UInt64(chunk.count)
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 10) {
                pending.append(chunk[start..<newline])
                try checkSize(UInt64(pending.count), limit: 32 * 1024 * 1024)
                try line(pending)
                pending.removeAll(keepingCapacity: true)
                start = newline + 1
            }
            pending.append(chunk[start...])
            try checkSize(UInt64(pending.count), limit: 32 * 1024 * 1024)
            trace?.amount(total, of: size)
        }
        if !pending.isEmpty { try line(pending) }
        return total
    }

    static func expandedSize(_ archive: URL, cancelled: @escaping () -> Bool) throws -> UInt64 {
        var size: UInt64 = 0
        try readGzip(archive, limit: limit, cancelled: cancelled) { reader in
            while let data = try reader.next(1_048_576) { size += UInt64(data.count) }
        }
        return size
    }

    static func inflateSQL(_ archive: URL, to file: URL, cancelled: @escaping () -> Bool = { false }) throws {
        let output = try newFile(file)
        defer { try? output.close() }
        try readGzip(archive, limit: limit, cancelled: cancelled) { reader in
            while let data = try reader.next(1_048_576) {
                try output.write(contentsOf: data)
                #if DEBUG
                RedmineWork.checkpoint?("sql", file)
                #endif
            }
        }
        try checkDumpTrailer(file)
    }

    static func copy(_ source: URL, to destination: URL, limit: UInt64 = limit,
                     trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool = { false }) throws {
        if trace?.step != .copyImport { trace?.update(.copy) }
        let fd = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw RedmineBackupCause.io(errno) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RedmineBackupCause.io(errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw invalid }
        try checkSize(UInt64(info.st_size), limit: limit)
        try copy(input, size: UInt64(info.st_size), to: destination, limit: limit, trace: trace, cancelled: cancelled)
    }

    static func copy(_ input: FileHandle, size expected: UInt64, to destination: URL, limit: UInt64,
                     trace: RestoreTrace?, cancelled: () -> Bool) throws {
        let output = try newFile(destination)
        defer { try? output.close() }
        var size: UInt64 = 0
        while let data = try input.read(upToCount: 1_048_576), !data.isEmpty {
            size += UInt64(data.count)
            try checkSize(size, limit: limit)
            if cancelled() { throw RedmineBackupCause.cancelled.error }
            try output.write(contentsOf: data)
            #if DEBUG
            RedmineWork.checkpoint?("copy", destination)
            #endif
            trace?.amount(size, of: expected)
        }
        guard size == expected else { throw invalid }
    }

    static func digest(_ file: URL, trace: RestoreTrace? = nil, cancelled: () -> Bool) throws -> (size: UInt64, sha256: String) {
        let input = try openRegular(file)
        defer { try? input.close() }
        var size: UInt64 = 0
        var info = stat()
        let total = trace != nil && fstat(input.fileDescriptor, &info) == 0 ? UInt64(max(0, info.st_size)) : 0
        var hash = SHA256()
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
            size += UInt64(chunk.count)
            try checkSize(size, limit: limit)
            if cancelled() { throw RedmineBackupCause.cancelled.error }
            hash.update(data: chunk)
            trace?.amount(size, of: total)
        }
        return (size, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static func openRegular(_ file: URL) throws -> FileHandle {
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw RedmineBackupCause.io(errno) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw RedmineBackupCause.io(errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw invalid }
        try checkSize(UInt64(info.st_size), limit: limit)
        return input
    }

    static func regularSize(_ file: URL, limit: UInt64 = limit) throws -> UInt64 {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw RedmineBackupCause.io(errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw invalid }
        try checkSize(UInt64(info.st_size), limit: limit)
        return UInt64(info.st_size)
    }

    static func newFile(_ file: URL) throws -> FileHandle {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == ENOSPC || errno == EDQUOT { throw RedmineBackupCause.space.error }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func field(_ bytes: ArraySlice<UInt8>) -> String? {
        let text = bytes.prefix { $0 != 0 }
        guard bytes.dropFirst(text.count).allSatisfy({ $0 == 0 }) else { return nil }
        return String(bytes: text, encoding: .utf8)
    }

    private static func octal(_ bytes: ArraySlice<UInt8>) -> UInt64? {
        let digits = bytes.drop(while: { $0 == 32 }).prefix(while: { $0 >= 48 && $0 <= 55 })
        guard !digits.isEmpty, bytes[digits.endIndex...].allSatisfy({ $0 == 0 || $0 == 32 }) else { return nil }
        return UInt64(String(decoding: digits, as: UTF8.self), radix: 8)
    }

    private static func readGzip(_ file: URL, limit: UInt64, trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool,
                                 body: (Reader) throws -> Void) throws {
        let total = try regularSize(file)
        try body(Reader(file: file, limit: limit, trace: trace, total: total, cancelled: cancelled))
    }

    private final class Reader {
        private let input: FileHandle
        private let capacity = 64 * 1024
        private let compressed: UnsafeMutablePointer<UInt8>
        private let limit: UInt64
        private let cancelled: () -> Bool
        private var stream = z_stream()
        private var count: UInt64 = 0
        private var finished = false

        private let trace: RestoreTrace?
        private let total: UInt64

        init(file: URL, limit: UInt64, trace: RestoreTrace?, total: UInt64, cancelled: @escaping () -> Bool) throws {
            self.trace = trace
            self.total = total
            input = try openRegular(file)
            compressed = .allocate(capacity: capacity)
            self.limit = limit
            self.cancelled = cancelled
            guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                compressed.deallocate()
                throw invalid
            }
        }

        deinit {
            inflateEnd(&stream)
            compressed.deallocate()
        }

        func next(_ size: Int) throws -> Data? {
            if finished { return nil }
            var result = Data(count: size)
            let length = try result.withUnsafeMutableBytes { bytes in
                stream.next_out = bytes.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = UInt32(size)
                defer { stream.next_out = nil }
                while stream.avail_out > 0 {
                    if cancelled() { throw RedmineBackupCause.cancelled.error }
                    if stream.avail_in == 0, let chunk = try input.read(upToCount: capacity), !chunk.isEmpty {
                        chunk.copyBytes(to: compressed, count: chunk.count)
                        stream.next_in = compressed
                        stream.avail_in = UInt32(chunk.count)
                    }
                    let code = inflate(&stream, Z_NO_FLUSH)
                    trace?.amount(UInt64(stream.total_in), of: total)
                    if code == Z_STREAM_END {
                        guard stream.avail_in == 0, try input.read(upToCount: 1)?.isEmpty != false else { throw invalid }
                        finished = true
                        break
                    }
                    guard code == Z_OK else { throw invalid }
                }
                return size - Int(stream.avail_out)
            }
            count += UInt64(length)
            try checkSize(count, limit: limit)
            if length == 0 { return nil }
            result.count = length
            return result
        }

        func exact(_ size: Int) throws -> Data {
            guard size > 0 else { return Data() }
            guard let data = try next(size), data.count == size else { throw invalid }
            return data
        }

        func skip(_ size: UInt64) throws {
            var remaining = size
            while remaining > 0 {
                let length = Int(min(remaining, 1_048_576))
                _ = try exact(length)
                remaining -= UInt64(length)
            }
        }

        func copy(_ size: UInt64, to output: FileHandle) throws {
            var remaining = size
            while remaining > 0 {
                let length = Int(min(remaining, 1_048_576))
                try output.write(contentsOf: exact(length))
                remaining -= UInt64(length)
            }
        }
    }
}
