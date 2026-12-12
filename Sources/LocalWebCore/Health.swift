import Foundation
import Darwin

enum Endpoint {
    case tcp(UInt16, address: String = "127.0.0.1")
    case unix(String)

    func address<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        switch self {
        case .tcp(let port, let address):
            if address.contains(":") {
                let size = MemoryLayout<sockaddr_in6>.size
                var addr = sockaddr_in6()
                addr.sin6_len = UInt8(size)
                addr.sin6_family = sa_family_t(AF_INET6)
                addr.sin6_port = port.bigEndian
                guard inet_pton(AF_INET6, address, &addr.sin6_addr) == 1 else { throw socketError(EINVAL) }
                return try withUnsafePointer(to: &addr) {
                    try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(size)) }
                }
            }
            let size = MemoryLayout<sockaddr_in>.size
            var addr = sockaddr_in()
            addr.sin_len = UInt8(size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { throw socketError(EINVAL) }
            return try withUnsafePointer(to: &addr) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(size)) }
            }
        case .unix(let path):
            var addr = sockaddr_un()
            let bytes = Array(path.utf8CString)
            guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                throw LocalWebError(StoredMessage("health.unix-socket-path-too-long", String(describing: path)))
            }
            let size = MemoryLayout<sockaddr_un>.size
            addr.sun_family = sa_family_t(AF_UNIX)
            addr.sun_len = UInt8(size)
            withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
            return try withUnsafePointer(to: &addr) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(size)) }
            }
        }
    }

    func openSocket() throws -> Int32 {
        let family: Int32
        switch self {
        case .tcp(_, let address): family = address.contains(":") ? AF_INET6 : AF_INET
        case .unix: family = AF_UNIX
        }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw socketError() }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    func checkUnused(removeStaleSocket: Bool = true, verifyingClosure: Bool = false) throws {
        let fd = try openSocket()
        defer { close(fd) }
        switch self {
        case .tcp(let port, let listenAddress):
            var enabled: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
            if try address({ bind(fd, $0, $1) }) != 0 {
                let problem = errno
                if problem == EADDRINUSE {
                    let owner = systemCommand("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"], timeout: 0.8)
                        .split(separator: "\n").dropFirst().first?.split(separator: " ").prefix(2).joined(separator: " ")
                    throw LocalWebError(StoredMessage("health.port-use", String(describing: port), String(describing: owner.map { "（\($0)）" } ?? "")))
                }
                if problem == EADDRNOTAVAIL {
                    if verifyingClosure {
                        let listeners = command(URL(fileURLWithPath: "/usr/sbin/lsof"),
                                                ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"])
                        // lsof returns 1 and no output for an empty selection. A wildcard
                        // bind also detects listeners outside the caller's process visibility.
                        if listeners.code == 1, !listeners.timedOut, listeners.text.isEmpty {
                            let wildcard = Endpoint.tcp(port, address: listenAddress.contains(":") ? "::" : "0.0.0.0")
                            try wildcard.checkUnused()
                            return
                        }
                    }
                    throw LocalWebError(StoredMessage("health.listen-address-unavailable", listenAddress))
                }
                throw LocalWebError(StoredMessage("health.cannot-check-port", String(describing: port), String(describing: String(cString: strerror(problem)))))
            }
        case .unix(let path):
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { try address { _, _ in () }; return }
                throw socketError()
            }
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
                throw LocalWebError(StoredMessage("health.another-file-exists-at-socket-path", String(describing: path)))
            }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            let result = try address { connect(fd, $0, $1) }
            guard result == -1, errno == ECONNREFUSED else {
                throw LocalWebError(StoredMessage("health.socket-use-or-unavailable", String(describing: path)))
            }
            if removeStaleSocket {
                var current = stat()
                guard lstat(path, &current) == 0, current.st_uid == info.st_uid, current.st_mode == info.st_mode,
                      current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
                    throw LocalWebError(StoredMessage("health.socket-use-or-unavailable", path))
                }
                try removeIfPresent(URL(fileURLWithPath: path))
            }
        }
    }

    func exchange(_ request: [UInt8], timeout: Duration = .milliseconds(850), done: ([UInt8]) -> Bool = { _ in false }) throws -> [UInt8] {
        let fd = try openSocket()
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw socketError() }
        let deadline = ContinuousClock.now + timeout
        let result = try address { connect(fd, $0, $1) }
        if result != 0 {
            guard errno == EINPROGRESS else { throw socketError() }
            try wait(fd, for: POLLOUT, until: deadline)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { throw socketError() }
            guard error == 0 else { throw socketError(error) }
        }
        try request.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try wait(fd, for: POLLOUT, until: deadline)
                let count = send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if count > 0 { offset += count }
                else if errno != EINTR && errno != EAGAIN { throw socketError() }
            }
        }
        var response: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while response.count < 32_768 {
            try wait(fd, for: POLLIN, until: deadline)
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return response }
            if count > 0 {
                response.append(contentsOf: buffer.prefix(count))
                if done(response) { return response }
            } else if errno != EINTR && errno != EAGAIN { throw socketError() }
        }
        throw LocalWebError(StoredMessage("health.health-check-response-too-large"))
    }
}

private func socketError(_ code: Int32 = errno) -> LocalWebError {
    LocalWebError(String(cString: strerror(code)))
}

private func wait(_ fd: Int32, for event: Int32, until deadline: ContinuousClock.Instant) throws {
    var descriptor = pollfd(fd: fd, events: Int16(event), revents: 0)
    while ContinuousClock.now < deadline {
        let result = poll(&descriptor, 1, 40)
        if result > 0 { return }
        if result < 0 && errno != EINTR { throw socketError() }
    }
    throw LocalWebError(StoredMessage("health.health-check-timed-out"))
}

func httpStatus(_ port: UInt16, path: String, timeout: Duration = .milliseconds(850)) -> Int? {
    let request = Array("HEAD \(path) HTTP/1.0\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n".utf8)
    guard let bytes = try? Endpoint.tcp(port).exchange(request, timeout: timeout, done: { $0.contains(10) }),
          let line = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline).first else { return nil }
    let fields = line.split(separator: " ", maxSplits: 2)
    guard fields.count >= 2, fields[0].hasPrefix("HTTP/1.") else { return nil }
    return Int(fields[1])
}

struct PageTarget: Hashable, Sendable {
    let id: String
    let creationId: UUID?
    let port: UInt16
    let path: String
    let php: String?
    let apache: ProcessIdentity
}

enum PageResponse: Equatable, Sendable {
    case checking, http(Int), unavailable

    var problem: String? {
        switch self {
        case .http(let code) where code >= 400: coreText("stack.site-returned-http", String(code))
        case .unavailable: coreText("stack.cannot-check-site-s-http-response")
        default: nil
        }
    }
}

// One worker per stack, shared across dashboard polls. Only completed probes have a TTL.
actor PageResponseMonitor {
    typealias Probe = @Sendable (PageTarget) async -> PageResponse
    private var targets: Set<PageTarget> = []
    private var results: [PageTarget: (response: PageResponse, checked: ContinuousClock.Instant)] = [:]
    private var worker: Task<Void, Never>?
    private let probe: Probe

    init(probe: @escaping Probe = { target in
        await Task.detached(priority: .utility) {
            guard identity(target.apache.pid) == target.apache else { return PageResponse.unavailable }
            return httpStatus(target.port, path: target.path, timeout: .seconds(15)).map(PageResponse.http) ?? .unavailable
        }.value
    }) {
        self.probe = probe
    }

    func observe(_ requested: [PageTarget]) -> [String: PageResponse] {
        targets = Set(requested)
        results = results.filter { targets.contains($0.key) }
        let due = requested.filter { target in
            results[target].map { $0.checked.duration(to: .now) >= .seconds(15) } ?? true
        }
        if worker == nil, !due.isEmpty {
            worker = Task {
                for target in due where targets.contains(target) {
                    let response = await probe(target)
                    if targets.contains(target) { results[target] = (response, .now) }
                }
                worker = nil
            }
        }
        return Dictionary(uniqueKeysWithValues: requested.map { ($0.id, results[$0]?.response ?? .checking) })
    }

    func finished(waitUpTo limit: Duration? = nil) async -> [String: PageResponse] {
        if let limit {
            let deadline = ContinuousClock.now + limit
            while worker != nil && !Task.isCancelled && .now < deadline {
                try? await Task.sleep(until: min(.now + .milliseconds(25), deadline), clock: .continuous)
            }
        } else {
            await worker?.value
        }
        return Dictionary(uniqueKeysWithValues: results.map { ($0.key.id, $0.value.response) })
    }
}

func httpBody(_ port: UInt16, path: String, nonce: String? = nil, revision: String? = nil) -> String? {
    var request = "GET \(path) HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n"
    if let nonce { request += "X-Localweb-Probe: \(nonce)\r\n" }
    request += "\r\n"
    guard let bytes = try? Endpoint.tcp(port).exchange(Array(request.utf8)),
          let response = String(bytes: bytes, encoding: .utf8),
          response.hasPrefix("HTTP/1.1 200 ") || response.hasPrefix("HTTP/1.0 200 "),
          let split = response.range(of: "\r\n\r\n") else { return nil }
    if let revision, !response[..<split.lowerBound].components(separatedBy: "\r\n").contains(where: {
        $0.lowercased() == "x-localweb-revision: \(revision.lowercased())"
    }) { return nil }
    return String(response[split.upperBound...])
}

enum FastCGI {
    static func frame(_ type: UInt8, _ content: [UInt8] = []) -> [UInt8] {
        [1, type, 0, 1, UInt8(content.count >> 8), UInt8(content.count & 255), 0, 0] + content
    }

    static func pong(in bytes: [UInt8]) -> Bool? {
        var offset = 0
        var output: [UInt8] = []
        while offset + 8 <= bytes.count {
            let length = Int(bytes[offset + 4]) * 256 + Int(bytes[offset + 5])
            let end = offset + 8 + length
            let next = end + Int(bytes[offset + 6])
            guard next <= bytes.count else { return nil }
            guard bytes[offset] == 1, bytes[offset + 2] == 0, bytes[offset + 3] == 1 else { return false }
            switch bytes[offset + 1] {
            case 6: output.append(contentsOf: bytes[(offset + 8)..<end])
            case 3:
                guard length == 8, bytes[(offset + 8)..<(offset + 13)].allSatisfy({ $0 == 0 }) else { return false }
                let response = String(decoding: output, as: UTF8.self)
                return response.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n") == "localweb-pong"
            default: break
            }
            offset = next
        }
        return nil
    }

    static func ping(_ socket: URL) -> Bool {
        let fields: [(String, String)] = [
            ("REQUEST_METHOD", "GET"), ("SERVER_PROTOCOL", "HTTP/1.1"),
            ("SCRIPT_NAME", "/localweb-ping"), ("SCRIPT_FILENAME", "/localweb-ping"),
            ("REQUEST_URI", "/localweb-ping"), ("DOCUMENT_URI", "/localweb-ping"),
        ]
        var params: [UInt8] = []
        for (key, value) in fields {
            params.append(UInt8(key.utf8.count))
            params.append(UInt8(value.utf8.count))
            params.append(contentsOf: key.utf8)
            params.append(contentsOf: value.utf8)
        }
        let request = frame(1, [0, 1, 0, 0, 0, 0, 0, 0]) + frame(4, params) + frame(4) + frame(5)
        guard let result = try? Endpoint.unix(socket.path).exchange(request, done: { pong(in: $0) != nil })
        else { return false }
        return pong(in: result) == true
    }
}
