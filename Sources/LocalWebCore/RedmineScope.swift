import Darwin
import Foundation
import Security

public enum RedmineScope: String, Codable, Sendable {
    case db, full
}

struct RedmineScopeRequest: Codable, Equatable {
    var version = 1
    let site: String
    let creationId: UUID
    let generation: UUID
    let previous: UUID?
    let scope: RedmineScope
    let supervisor: ProcessIdentity?
    let database: ProcessIdentity?
    var expires = Date().addingTimeInterval(40)
    var requester = identity(getpid())
    var uptimeDeadline: TimeInterval? = ProcessInfo.processInfo.systemUptime + 40

    var expired: Bool {
        uptimeDeadline.map { ProcessInfo.processInfo.systemUptime >= $0 } ?? (Date() >= expires)
    }

    var isLive: Bool {
        guard let requester else { return false }
        return !expired && identity(requester.pid) == requester
    }

    func matches(_ context: RedmineContext) -> Bool {
        version == 1 && site == context.site.id && creationId == context.creationId
    }

    func follows(_ ack: RedmineScopeAcknowledgement) -> Bool {
        version == 1 && ack.version == version && site == ack.site && creationId == ack.creationId &&
            previous == ack.generation && generation != previous &&
            (ack.webClosureUnverified == true ? scope == .db : scope != ack.scope) &&
            supervisor == ack.supervisor && database == ack.database
    }
}

struct RedmineScopeAcknowledgement: Codable, Equatable {
    var version = 1
    let site: String
    let creationId: UUID
    let generation: UUID
    let scope: RedmineScope
    let supervisor: ProcessIdentity
    let database: ProcessIdentity
    var failure: StoredMessage?
    var stopping: Bool?
    var webClosureUnverified: Bool?

    func matches(_ context: RedmineContext, supervisor process: ProcessIdentity) -> Bool {
        version == 1 && site == context.site.id && creationId == context.creationId && supervisor == process &&
            owned(readRecord("mariadb", context.files)) == database
    }
}

struct RedmineDatabaseHold: Codable, Equatable {
    let creationId: UUID
    let data: FolderIdentity
    let intent: UUID
    var database: ProcessIdentity?

    func matches(_ context: RedmineContext, database process: ProcessIdentity) -> Bool {
        let record = readRecord("mariadb", context.files)
        return creationId == context.creationId && data == (try? FolderIdentity(context.files.data)) &&
            record?.process == process && (database == process || record?.databaseAdminIntent == intent)
    }
}

struct RedmineStartupRetry: Codable, Equatable {
    let site: String
    let creationId: UUID
    let root: FolderIdentity
    let process: ProcessIdentity
    let deadline: TimeInterval
}

func redmineBootSession() -> UUID? {
    var uuid = [UInt8](repeating: 0, count: 64)
    var size = uuid.count
    guard sysctlbyname("kern.bootsessionuuid", &uuid, &size, nil, 0) == 0 else { return nil }
    return UUID(uuidString: String(decoding: uuid.prefix { $0 != 0 }, as: UTF8.self))
}

struct RedmineAgentStopIntent: Codable, Equatable {
    var version = 1
    let site: String
    let creationId: UUID
    let session: String?
    var requested: RedmineScope?

    static func loginSession() -> String? {
        var id: SecuritySessionId = 0
        var attributes = SessionAttributeBits()
        guard SessionGetInfo(callerSecuritySession, &id, &attributes) == errSecSuccess,
              attributes.contains(.sessionHasGraphicAccess), id != 0, let boot = redmineBootSession() else { return nil }
        return "\(boot.uuidString)/\(id)"
    }

    func scope(in context: RedmineContext, session current: String?) throws -> RedmineScope {
        guard version == 1, site == context.site.id, creationId == context.creationId else { throw CreationMismatch() }
        if requested == .full { return .full }
        if let current, let session, session != current { return .full }
        return .db
    }
}

extension RedmineContext {
    var uncertainScopeFile: URL { files.run.appending(path: "scope-unconfirmed.json") }
    var scopeRequest: URL { files.run.appending(path: "scope-request.json") }
    var scopeAccepted: URL { files.run.appending(path: "scope-accepted.json") }
    var scopeAck: URL { files.run.appending(path: "scope-ack.json") }
    var scopeLock: URL { files.run.appending(path: ".scope.lock") }
    var agentIntent: URL { files.run.appending(path: "agent-stop.json") }
    var startupRetryFile: URL { files.run.appending(path: "startup-retry.json") }

    // This receipt can identify a job for bootout only. It never grants
    // ownership of the previous supervisor's children or scope.
    var startupRetry: RedmineStartupRetry? {
        let now = ProcessInfo.processInfo.systemUptime
        guard let retry = try? scopeRecord(RedmineStartupRetry.self, at: startupRetryFile),
              retry.site == site.id, retry.creationId == creationId, retry.root == (try? FolderIdentity(files.root)),
              retry.deadline > now, retry.deadline <= now + 60,
              checkRecordedSupervisor(retry.process, home: home, site: site.id, mode: "agent") == .running
        else { return nil }
        return retry
    }

    func clearStartupRetry(_ process: ProcessIdentity) {
        if let retry = try? scopeRecord(RedmineStartupRetry.self, at: startupRetryFile),
           retry.process == process, retry.site == site.id, retry.creationId == creationId {
            try? removeRedmineRecord(startupRetryFile)
        }
    }

    var waitingAgentFile: URL { files.run.appending(path: "waiting-agent.json") }

    // A refused automatic start cannot overwrite evidence from another attempt.
    var waitingAgent: ProcessIdentity? {
        for file in [waitingAgentFile, failedSupervisorFile] {
            if let process = try? scopeRecord(ProcessIdentity.self, at: file),
               checkRecordedSupervisor(process, home: home, site: site.id, mode: "agent") == .running {
                return process
            }
        }
        return nil
    }

    var failedSupervisorFile: URL { files.run.appending(path: "failed-agent.json") }
    // Preserve a DB-only request across interrupted cleanup, even for legacy
    // registrations. An explicit full start supersedes it.
    var recoveredDBIntent: URL { files.state.appending(path: "recovered-db-only.json") }
    var agentPolicy: URL { files.state.appending(path: "agent-scope.json") }

    func persistAgentScope(_ scope: RedmineScope) throws {
        let value = RedmineAgentStopIntent(site: site.id, creationId: creationId,
            session: RedmineAgentStopIntent.loginSession(), requested: scope)
        try writeScope(value, to: agentPolicy)
        try writeScope(value, to: agentIntent)
        if scope == .full { try removeRedmineRecord(recoveredDBIntent) }
    }

    func registeredAgentScope(registrationFile: URL? = nil) throws -> RedmineScope {
        if !entryIsMissing(recoveredDBIntent) { return .db }
        let policy = try scopeRecord(RedmineAgentStopIntent.self, at: agentPolicy)
        let intent = try scopeRecord(RedmineAgentStopIntent.self, at: agentIntent)
        if let policy, policy == intent {
            return try policy.scope(in: self, session: RedmineAgentStopIntent.loginSession())
        }
        if policy != nil || intent != nil { return .db }
        // Only a registration predating scope support can lack both records.
        let file = registrationFile ?? agentFile
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        guard let fields = plist as? [String: Any], fields["Label"] as? String == label,
              let args = fields["ProgramArguments"] as? [String],
              Array(args.dropFirst()) == ["--home", home.path, "redmine", "supervise", "--site", site.id, "--mode", "agent"]
        else { throw CreationMismatch() }
        guard fields["LocalWebScopeFormat"] == nil else { return .db }
        if let ack = try scopeRecord(RedmineScopeAcknowledgement.self, at: scopeCheckpoint),
           ack.site == site.id, ack.creationId == creationId, ack.scope == .db || ack.webClosureUnverified == true { return .db }
        if try unresolvedScopeRequest() != nil { return .db }
        for file in [scopeRequest, scopeAccepted] {
            if let request = try scopeRecord(RedmineScopeRequest.self, at: file), request.matches(self),
               request.scope == .db { return .db }
        }
        return .full
    }

    func unresolvedScopeRequest() throws -> RedmineScopeRequest? {
        guard let request = try scopeRecord(RedmineScopeRequest.self, at: uncertainScopeFile) else { return nil }
        guard request.matches(self) else { throw CreationMismatch() }
        if let ack = try scopeRecord(RedmineScopeAcknowledgement.self, at: scopeAck),
           try scopeRecord(RedmineScopeAcknowledgement.self, at: scopeCheckpoint) == ack,
           ack.version == request.version, ack.site == request.site, ack.creationId == request.creationId,
           ack.generation == request.generation, request.supervisor.map({ $0 == ack.supervisor }) ?? true,
           request.database.map({ $0 == ack.database }) ?? true { return nil }
        return request
    }

    var holdFile: URL { files.run.appending(path: "db-admin-hold.json") }

    func scopeRecord<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
        try readRedminePrivateRecord(type, at: file)
    }

    func writeScope<T: Encodable>(_ value: T, to file: URL) throws {
        try writeRedminePrivate(JSONEncoder().encode(value), to: file)
    }

    // Callers hold scopeLock. Moving the only cancellable receipt consumes
    // the grant even if the accepted file is later lost.
    func consumeScopeRequest(_ request: RedmineScopeRequest) throws {
        guard entryIsMissing(scopeAccepted),
              try scopeRecord(RedmineScopeRequest.self, at: scopeRequest) == request,
              rename(scopeRequest.path, scopeAccepted.path) == 0 else { throw CreationMismatch() }
    }

    var scopeCheckpoint: URL { files.state.appending(path: "scope-confirmed.json") }

    func publishScope(_ ack: RedmineScopeAcknowledgement) throws {
        try writeScope(ack, to: scopeCheckpoint)
        try writeScope(ack, to: scopeAck)
        if !entryIsMissing(uncertainScopeFile), try unresolvedScopeRequest() == nil {
            try removeRedmineRecord(uncertainScopeFile)
        }
    }

    func acknowledgement(for process: ProcessIdentity) throws -> RedmineScopeAcknowledgement? {
        if let direct = readRecord(RedmineSupervisorMode.direct.record, files),
           direct.process == process, direct.transition == .stopping { return nil }
        let ack = try scopeRecord(RedmineScopeAcknowledgement.self, at: scopeAck)
        guard let ack, ack.matches(self, supervisor: process),
              try scopeRecord(RedmineScopeAcknowledgement.self, at: scopeCheckpoint) == ack else { return nil }
        return ack
    }
}

func redmineRetryScope(_ confirmed: RedmineScopeAcknowledgement, disk: RedmineScopeAcknowledgement?,
                       agentPolicy: RedmineScope?) -> RedmineScope {
    guard confirmed.version == 1, disk == confirmed, agentPolicy != .db, confirmed.failure == nil else { return .db }
    return confirmed.scope
}

extension LocalStack {
    // The root operation lock serializes controllers. The supervisor only takes
    // the site-specific scope lock when accepting, committing or cancelling.
    func changeRedmineScope(_ context: RedmineContext, to scope: RedmineScope, expecting expected: RedmineScopeAcknowledgement? = nil, timeout: Double = 6,
                            launchd: RedmineLaunchd = .live) throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        guard try !launchd.daemonActive(context, deadline: deadline) else { throw LocalWebError(StoredMessage("redmine.scope-daemon")) }
        let processes = try supervisorProcesses(context)
        guard processes.count == 1, let process = processes.first,
              let ack = try context.acknowledgement(for: process) else {
            throw LocalWebError(StoredMessage("redmine.scope-unsupported"))
        }
        if let expected, ack != expected { throw CreationMismatch() }
        if let pending = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted),
           pending.supervisor == process { throw LocalWebError(StoredMessage("redmine.scope-busy")) }
        if ack.webClosureUnverified == true && scope != .db { throw LocalWebError(ack.failure ?? StoredMessage("redmine.partial-web-unknown")) }
        if ack.scope == scope && ack.webClosureUnverified != true {
            if let failure = ack.failure { throw LocalWebError(failure) }
            if scope == .db { try verifyClosedRedmineWeb(context) }
            return
        }
        var request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                                          previous: ack.generation, scope: scope, supervisor: process, database: ack.database)
        request.expires = Date().addingTimeInterval(timeout)
        request.uptimeDeadline = ProcessInfo.processInfo.systemUptime + timeout
        do {
            try withLocalLock(at: context.scopeLock, deadline: deadline) {
                guard entryIsMissing(context.scopeAccepted) else { throw LocalWebError(StoredMessage("redmine.scope-busy")) }
                if let pending = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest), pending.isLive {
                    throw LocalWebError(StoredMessage("redmine.scope-busy"))
                }
                try context.writeScope(request, to: context.scopeRequest)
            }
        } catch is LocalLockTimeout {
            // The request was never published.
            throw LocalWebError(StoredMessage("redmine.scope-busy"))
        }
        try waitForScopeRequest(context, request: request, process: process, timeout: timeout)
    }

    func waitForScopeRequest(_ context: RedmineContext, request: RedmineScopeRequest, process: ProcessIdentity,
                             timeout: Double, childExited: (() -> Bool)? = nil, completionTimeout: Double = 100) throws {
        func unconfirmed() -> RedmineScopeUncertain {
            try? context.writeScope(request, to: context.uncertainScopeFile)
            return RedmineScopeUncertain(generation: request.generation)
        }
        func response() throws -> RedmineScopeAcknowledgement? {
            guard let ack = try context.acknowledgement(for: process), ack.generation == request.generation,
                  try supervisorProcesses(context) == [process],
                  request.database == nil || request.database == ack.database else { return nil }
            return ack
        }
        func terminalFailure() -> StoredMessage? {
            // This generation-bound diagnostic survives the supervisor's exit.
            // It cannot authorize a database operation.
            guard request.scope == .full, request.previous != nil else { return nil }
            let ack: RedmineScopeAcknowledgement?
            do {
                ack = try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck)
                    ?? context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeCheckpoint)
            } catch { return nil }
            guard let ack, ack.stopping == true, ack.version == 1, ack.generation == request.generation,
                  ack.site == context.site.id, ack.creationId == context.creationId,
                  ack.supervisor == process, ack.database == request.database else { return nil }
            return ack.failure
        }
        func accepted() -> Bool {
            (try? context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted)) == request
        }
        func stopped() -> Bool {
            childExited?() ?? (serviceProcessState(process) == .stopped)
        }
        func completed() -> Bool {
            (try? response()) != nil || terminalFailure() != nil || stopped()
        }
        let remaining = min(timeout, max(0, (request.uptimeDeadline ?? .infinity) - ProcessInfo.processInfo.systemUptime))
        let deadline = ContinuousClock.now + .seconds(remaining)
        _ = eventually(seconds: remaining) { completed() || accepted() }
        func lockedScope<T>(until limit: ContinuousClock.Instant, _ body: () throws -> T) throws -> T {
            do { return try withLocalLock(at: context.scopeLock, deadline: limit, body) }
            catch is LocalLockTimeout { throw unconfirmed() }
        }
        let applying = try lockedScope(until: deadline) {
            if terminalFailure() != nil { return false }
            if !entryIsMissing(context.scopeAccepted) {
                guard accepted() else { throw unconfirmed() }
                return true
            }
            if try response() != nil { return false }
            guard try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest) == request else {
                throw unconfirmed()
            }
            try removeRedmineRecord(context.scopeRequest)
            if stopped(), let failure = try context.scopeRecord(StoredMessage.self, at: context.startupFailureFile) {
                throw LocalWebError(failure)
            }
            throw LocalWebError(StoredMessage("redmine.scope-timeout"))
        }
        let finalDeadline = applying ? ContinuousClock.now + .seconds(completionTimeout) : deadline
        if applying { _ = eventually(seconds: completionTimeout, completed) }
        let failure = try lockedScope(until: finalDeadline) { () -> StoredMessage? in
            if let failure = terminalFailure() { return failure }
            guard let ack = try response() else { throw unconfirmed() }
            if try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest) == request {
                try removeRedmineRecord(context.scopeRequest)
            }
            if let failure = ack.failure { throw LocalWebError(failure) }
            guard ack.scope == request.scope else { throw CreationMismatch() }
            return nil
        }
        if let failure {
            do {
                try finishRejectedPromotion(context, supervisor: process)
            } catch {
                throw LocalWebError(.localized("redmine.startup-and-cleanup-failed", [terminalFailure() ?? failure, StoredMessage(error)]))
            }
            throw LocalWebError(terminalFailure() ?? failure)
        }
    }
}

struct RedmineScopeUncertain: MessageError {
    let generation: UUID
    var message: StoredMessage { StoredMessage("redmine.scope-uncertain", generation.uuidString) }
}
