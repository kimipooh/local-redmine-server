import Darwin
import Foundation

public enum RedmineUnregistrationStage: String, Codable, Sendable {
    case stopping, removingAgent, verifying, unregistered

    public var remaining: [Self] {
        switch self {
        case .stopping: [.stopping, .removingAgent, .verifying]
        case .removingAgent: [.removingAgent, .verifying]
        case .verifying: [.verifying]
        case .unregistered: []
        }
    }
}

public struct RedmineUnregistrationStatus: Codable, Sendable {
    public let stage: RedmineUnregistrationStage
    public let completed: [RedmineUnregistrationStage]
    public let remaining: [RedmineUnregistrationStage]
    public let waitingForDaemon: Bool
    public let daemonRemovalCommands: [String]
    public let startedAt: Date
}

public struct RedmineUnregistrationPlan: Sendable {
    public let site: String
    public let name: String
    public let label: String
    fileprivate let registration: RedmineUnregistrationRecord
}

fileprivate struct RedmineUnregistrationRecord: Codable, Sendable {
    let site: String
    let creationId: UUID
    let database: String
    let sharedRoot: URL
    let sharedIdentity: FolderIdentity
    let label: String
    let startedAt: Date
    let retainedWorkspace: Bool
    var stage: RedmineUnregistrationStage
    var waitingForDaemon: Bool

    init(_ context: RedmineContext) throws {
        site = context.site.id
        creationId = context.creationId
        database = context.database
        sharedRoot = context.settings.sharedRoot
        sharedIdentity = try FolderIdentity(sharedRoot)
        label = context.label
        startedAt = Date()
        retainedWorkspace = !entryIsMissing(context.files.root)
        stage = .stopping
        waitingForDaemon = false
    }

    func verify(_ context: RedmineContext, requireSharedRoot: Bool) throws {
        guard site == context.site.id, creationId == context.creationId, database == context.database,
              label == context.label, sharedRoot == context.settings.sharedRoot,
              startedAt.timeIntervalSinceReferenceDate.isFinite,
              stage != .unregistered || !waitingForDaemon else {
            throw LocalWebError(StoredMessage("redmine.unregister-identity"))
        }
        if requireSharedRoot || !entryIsMissing(sharedRoot) {
            guard sharedIdentity == (try FolderIdentity(sharedRoot)) else {
                throw LocalWebError(StoredMessage("redmine.unregister-identity"))
            }
        }
    }

    func status(_ launchd: RedmineLaunchd) -> RedmineUnregistrationStatus {
        let steps = RedmineUnregistrationStage.stopping.remaining
        return .init(stage: stage, completed: Array(steps.dropLast(stage.remaining.count)),
              remaining: stage.remaining, waitingForDaemon: waitingForDaemon,
              daemonRemovalCommands: waitingForDaemon ? launchd.daemonRemovalCommands(label) : [],
              startedAt: startedAt)
    }
}

extension RedmineContext {
    private var unregistrationFile: URL {
        home.appending(path: "redmine-unregistration/\(site.id).json")
    }

    fileprivate func unregistrationRecord(requireSharedRoot: Bool = false) throws -> RedmineUnregistrationRecord? {
        if entryIsMissing(unregistrationFile) { return nil }
        try requireRedminePrivate(unregistrationFile.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
        try requireRedminePrivate(unregistrationFile, mode: 0o600, type: S_IFREG)
        let record = try decode(RedmineUnregistrationRecord.self, from: unregistrationFile)
        try record.verify(self, requireSharedRoot: requireSharedRoot)
        return record
    }

    fileprivate func writeUnregistration(_ record: RedmineUnregistrationRecord) throws {
        let parent = unregistrationFile.deletingLastPathComponent()
        if entryIsMissing(parent) { try directory(parent, privateAccess: true) }
        try writeRedminePrivate(JSONEncoder().encode(record), to: unregistrationFile)
    }

    func unregistrationStatus(launchd: RedmineLaunchd = .live) throws -> RedmineUnregistrationStatus? {
        try unregistrationRecord()?.status(launchd)
    }

    func requireRedmineRegistered() throws {
        guard let record = try unregistrationRecord() else { return }
        throw LocalWebError(StoredMessage(record.stage == .unregistered
            ? "redmine.unregister-complete" : "redmine.unregister-in-progress"))
    }

    func requireRedmineRestoreWorkspace() throws {
        // The installer may resume its own partial workspace after an interruption.
        // A workspace retained at unregistration must be complete before swapping it.
        if try unregistrationRecord()?.retainedWorkspace == true,
           try entryIsMissing(files.root) || journal().stage != .complete {
            throw LocalWebError(StoredMessage("redmine.unregister-incomplete-restore"))
        }
    }

    func finishRedmineRegistration() throws {
        try removeIfPresent(unregistrationFile)
    }
}

extension LocalStack {
    public func redmineUnregistrationStatus(id: String) throws -> RedmineUnregistrationStatus? {
        let (context, _) = try redmineLocalOrRegisteredContext(id)
        return try context.unregistrationStatus()
    }

    public func redmineUnregistrationPlan(id: String) throws -> RedmineUnregistrationPlan {
        // No lock file or journal is created by planning. Execution revalidates under the lock.
        let context = try redmineContext(id)
        try context.requireRegularRedmineSite()
        try requireNoRedmineRestore(context)
        try context.requireRedmineRegistered()
        try verifyRedmineUnregistrationWorkspace(context)
        return try RedmineUnregistrationPlan(site: id, name: context.site.name, label: context.label,
                                            registration: RedmineUnregistrationRecord(context))
    }

    @discardableResult
    public func unregisterRedmine(id: String, confirming plan: RedmineUnregistrationPlan? = nil) throws -> RedmineUnregistrationStatus {
        try unregisterRedmine(id: id, confirming: plan, launchd: .live)
    }

    @discardableResult
    func unregisterRedmine(id: String, confirming plan: RedmineUnregistrationPlan? = nil,
                           launchd: RedmineLaunchd) throws -> RedmineUnregistrationStatus {
        try locked {
            let context = try redmineContext(id)
            try context.requireRegularRedmineSite()
            try plan?.registration.verify(context, requireSharedRoot: true)
            try requireNoRedmineRestore(context)
            var record = try context.unregistrationRecord(requireSharedRoot: true) ?? RedmineUnregistrationRecord(context)
            if record.stage == .unregistered { return record.status(launchd) }
            try verifyRedmineUnregistrationWorkspace(context)
            try recoverStoppedRedmineForMaintenance(context, launchd: launchd)
            try requireRedmineMaintenanceAccess(id)
            try context.writeUnregistration(record)

            // launchd can respawn a daemon until the user removes its job.
            if try launchd.daemonActive(context) {
                record.waitingForDaemon = true
                try context.writeUnregistration(record)
                return record.status(launchd)
            }
            if record.waitingForDaemon {
                record.waitingForDaemon = false
                try context.writeUnregistration(record)
            }
            if record.stage == .stopping {
                try stopForUnregistration(context, record: record, launchd: launchd)
                record.stage = .removingAgent
                try context.writeUnregistration(record)
            }
            if record.stage == .removingAgent {
                try unregisterRedmineAgent(context, launchd: launchd)
                record.stage = .verifying
                try context.writeUnregistration(record)
            }
            if try launchd.daemonPresent(context) {
                record.waitingForDaemon = true
            } else {
                try verifyRedmineUnregistrationStopped(context, launchd: launchd, agentRemoved: true)
                record.stage = .unregistered
            }
            try context.writeUnregistration(record)
            return record.status(launchd)
        }
    }

    public func cancelRedmineUnregistration(id: String) throws {
        try cancelRedmineUnregistration(id: id, launchd: .live)
    }

    func cancelRedmineUnregistration(id: String, launchd: RedmineLaunchd) throws {
        try locked {
            let context = try redmineContext(id)
            guard let record = try context.unregistrationRecord(requireSharedRoot: true),
                  record.stage != .unregistered else {
                throw LocalWebError(StoredMessage("redmine.unregister-no-cancellation"))
            }
            try verifyRedmineUnregistrationWorkspace(context)
            if try launchd.daemonActive(context) {
                throw LocalWebError(StoredMessage("redmine.unregister-daemon-wait",
                                                  launchd.daemonRemovalCommands(context.label).joined(separator: "\n")))
            }
            try stopForUnregistration(context, record: record, launchd: launchd)
            try verifyRedmineUnregistrationStopped(context, launchd: launchd, agentRemoved: false)
            try context.finishRedmineRegistration()
        }
    }

    public func reattachRedmine(id: String) throws {
        try reattachRedmine(id: id, launchd: .live)
    }

    func reattachRedmine(id: String, launchd: RedmineLaunchd) throws {
        try locked {
            let context = try redmineContext(id)
            try requireNoRedmineRestore(context)
            guard try context.unregistrationRecord(requireSharedRoot: true)?.stage == .unregistered else {
                throw LocalWebError(StoredMessage("redmine.reattach-requires-unregistered"))
            }
            do {
                let journal = try requireInstalledRedmine(context)
                // .complete is only written after the schema ownership token is verified.
                guard context.site.redmine?.version == journal.version, journal.databaseCreationPending != true,
                      try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
            } catch {
                throw LocalWebError(StoredMessage("redmine.reattach-data-mismatch"))
            }
            guard try !launchd.daemonPresent(context) else {
                throw LocalWebError(StoredMessage("redmine.unregister-daemon-wait",
                                                  launchd.daemonRemovalCommands(context.label).joined(separator: "\n")))
            }
            try verifyRedmineUnregistrationStopped(context, launchd: launchd, agentRemoved: true)
            try context.finishRedmineRegistration()
        }
    }

    private func stopForUnregistration(_ context: RedmineContext, record: RedmineUnregistrationRecord,
                                       launchd: RedmineLaunchd) throws {
        if record.retainedWorkspace || !entryIsMissing(context.files.root) {
            try stopRedmine(context, launchd: launchd)
            return
        }
        // A registration can exist before installation ever creates the workspace.
        // Verify the absence of jobs and processes independently of missing receipts.
        try verifyRedmineUnregistrationStopped(context, launchd: launchd, agentRemoved: true)
        let home = NSRegularExpression.escapedPattern(for: context.home.path)
        let workspace = NSRegularExpression.escapedPattern(for: context.files.root.path)
        let site = NSRegularExpression.escapedPattern(for: context.site.id)
        let pattern = "(\(workspace)(/|[[:space:]]|$)|--home \(home) redmine supervise --site \(site)([[:space:]]|$))"
        let result = command(URL(fileURLWithPath: "/usr/bin/pgrep"), ["-U", String(geteuid()), "-f", pattern])
        guard result.code == 1, !result.timedOut, result.text.isEmpty, entryIsMissing(context.files.root) else {
            throw LocalWebError(StoredMessage("redmine.supervisor-shutdown-unverified"))
        }
    }

    private func verifyRedmineUnregistrationWorkspace(_ context: RedmineContext) throws {
        if !entryIsMissing(context.files.root) {
            let journal = try context.journal()
            guard context.site.redmine?.version == journal.version else {
                throw LocalWebError(StoredMessage("redmine.unregister-identity"))
            }
        }
    }

    private func verifyRedmineUnregistrationStopped(_ context: RedmineContext, launchd: RedmineLaunchd,
                                                    agentRemoved: Bool) throws {
        guard try !agentLoaded(context, launchd: launchd),
              !agentRemoved || entryIsMissing(launchd.agentFile(context)),
              try supervisorProcesses(context).isEmpty else {
            throw LocalWebError(StoredMessage("redmine.unregister-verification"))
        }
        for service in RedmineService.allCases {
            guard try redmineOwnedProcess(service.rawValue, files: context.files) == nil else {
                throw LocalWebError(StoredMessage("redmine.unregister-verification"))
            }
        }
    }
}
