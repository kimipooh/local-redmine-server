import CLocalWeb
import Darwin
import Foundation
import OSLog

public struct RedmineStatus: Codable, Sendable {
    public let site: String
    public let version: String
    public let localRoot: URL
    public let sharedRoot: URL
    public let dataDirectory: URL
    public let database: String
    public let databaseSocket: String
    public let databaseConnected: Bool
    // Legacy status JSON field. DB administration has its own runtime.
    public let phpSocket: String
    public let ports: RedminePorts?
    public let lan: RedmineLAN?
    public let lanSettings: RedmineLANSettings?
    public let activeLAN: RedmineLANConfiguration?
    public let activeWebURL: URL?
    public let activeLANURL: URL?
    public let lanChangesPending: Bool
    public let startupFailure: String?
    public internal(set) var startupRetrying: Bool? = nil
    public let webURL: URL?
    public let databaseAdminURL: URL?
    public let installationStage: String?
    public let initialLocale: String?
    public let importedFromBackup: Bool
    public var installed: Bool { installationStage == String(describing: RedmineJournal.Stage.complete) }
    public var canChooseInitialLocale: Bool {
        guard let installationStage else { return true }
        return [RedmineJournal.Stage.started, .extracted].contains { String(describing: $0) == installationStage }
    }
    public let launchdLabel: String
    public let agentInstalled: Bool
    public let agentLoaded: Bool
    public var scope: RedmineScope? = nil
    public var users: [String]? = nil
    public var scopeOperation: UUID? = nil
    public var scopeOperationState: String? = nil
    public var usageReason: String? = nil
    public internal(set) var supervisorPID: Int32?
    public let services: [String: Int32]
    public internal(set) var components: RedmineComponents?
    public internal(set) var responding: Bool
    public let pendingGenerations: [RedmineGeneration]
    public let availableGenerations: [RedmineGeneration]
    public internal(set) var legacyGenerationIDs: Set<UUID>? = nil
    public let generationHeads: [UUID]
    public let hasGenerationBranches: Bool
    public let generationIssues: [String]
    public internal(set) var temporaryData: [RedmineTemporaryData]? = nil
    public let lastLocalSaveAt: Date?
    public let lastPublishedAt: Date?
    public var saveStatus: RedmineSaveStatus? = nil
    package var backupRuns: RedmineRunHistory?
    package var backupSourceMacs: [UUID: String]?
    public internal(set) var backupKeepOverride: Int? = nil
    public var localRestoreGeneration: RedmineGeneration? = nil
    public var localVerifiedGenerations: [RedmineGeneration]? = nil
    public var prunedGenerations: [RedmineGeneration]? = nil
    public var pruningGenerations: [RedmineGeneration]? = nil
    public let restoreRecoveryRequired: Bool
    public let unregistration: RedmineUnregistrationStatus?
    public internal(set) var trial: RedmineTrial? = nil
}

public struct RedmineDashboardRuntime: Sendable {
    public let installed: Bool
    public let responding: Bool
    public let startupFailure: String?
    public let hasLiveProcesses: Bool
    public let agentLoaded: Bool
    public let recoveryRequired: Bool
    public let mariaDBRunning: Bool
    public var scope: RedmineScope? = nil
    public var supervisorRunning = false
    public var startupRetrying = false
    public var stopFailed = false
    public var scopeOperationState: String? = nil
    public var closureUnverified = false
    public internal(set) var components: RedmineComponents? = nil
}

public enum RedmineStopResult: Sendable {
    case stopped
    case database(String)
    case unregistration(String)

    public var reason: String? {
        switch self {
        case .stopped: nil
        case .database(let reason), .unregistration(let reason): reason
        }
    }
    public var scope: String {
        switch self {
        case .stopped: "stopped"
        case .database: "db"
        case .unregistration: "unverified"
        }
    }
}

public enum RedmineLogService: String, CaseIterable, Sendable {
    case supervisor, mariadb, puma, httpd
}

enum RedmineSupervisorMode: String {
    case direct, agent, daemon
    var record: String { "supervisor-\(rawValue)" }
}

// Only the parent that spawned this PID owns its wait status. A process source
// also reaps the child after a successful start, even if it removes its record.
private final class RedmineDirectChild: @unchecked Sendable {
    private let pid: Int32
    private let lock = NSLock()
    private var source: DispatchSourceProcess?
    private var failure: StoredMessage?

    init(_ process: ProcessIdentity) {
        pid = process.pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        self.source = source
        source.setEventHandler { _ = self.exitFailure(afterExitNotification: true) }
        source.activate()
    }

    func exitFailure(afterExitNotification: Bool = false) -> StoredMessage? {
        lock.lock()
        defer { lock.unlock() }
        guard let source else { return failure }
        if afterExitNotification {
            // Wait until the status is available, leaving it for lw_reap_child below.
            var status = siginfo_t()
            while waitid(P_PID, id_t(pid), &status, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
        }
        var code: Int32 = -1
        var signal: Int32 = 0
        let result = lw_reap_child(pid, &code, &signal)
        if result == 0 { return nil }
        if result > 0 {
            failure = StoredMessage(signal == 0 ? "redmine.supervisor-exit-code" : "redmine.supervisor-exit-signal",
                                    String(signal == 0 ? code : signal))
        }
        source.cancel()
        self.source = nil
        return failure
    }
}

public struct RedmineDaemonPlan: Sendable {
    public let plist: Data
    public let installationCommands: [String]
    public let removalCommands: [String]
    public var commands: [String] { installationCommands + removalCommands }
}

struct RedmineStopExpectation: Equatable {
    let mode: RedmineSupervisorMode
    let ack: RedmineScopeAcknowledgement
}

struct RedmineLaunchd {
    let agentDirectory: URL
    let daemonDirectory: URL
    let run: ([String], Double) -> CommandResult

    static var live: Self {
        Self(agentDirectory: RedmineContext.agentDirectory,
             daemonDirectory: URL(fileURLWithPath: "/Library/LaunchDaemons"),
             run: { command(URL(fileURLWithPath: "/bin/launchctl"), $0, timeout: $1) })
    }

    var agentDomain: String { "gui/\(geteuid())" }

    func agentFile(_ context: RedmineContext) -> URL {
        agentDirectory.appending(path: context.agentFile.lastPathComponent)
    }

    func daemonPresent(_ context: RedmineContext) throws -> Bool {
        try !entryIsMissing(daemonFile(context.label)) || daemonActive(context)
    }

    func daemonActive(_ context: RedmineContext, deadline: ContinuousClock.Instant? = nil) throws -> Bool {
        try redmineSupervisor(.daemon, context: context) != nil ||
            loaded(domain: "system", label: context.label, deadline: deadline)
    }

    func daemonRemovalCommands(_ label: String) -> [String] {
        ["sudo /bin/launchctl bootout \(shellQuote("system/" + label))",
         "sudo /bin/rm \(shellQuote(daemonFile(label).path))"]
    }

    func daemonFile(_ label: String) -> URL {
        daemonDirectory.appending(path: "\(label).plist")
    }

    // Only repeat read-only inspection. A partial timeout is neither a loaded
    // job nor a confirmed absence, even if its output resembles either result.
    func inspect(domain: String, label: String, deadline: ContinuousClock.Instant?) -> CommandResult {
        var result = CommandResult(code: -1, text: coreText("redmine.supervisor-shutdown-unverified"), timedOut: true)
        repeat {
            var timeout = 4.0
            if let deadline {
                let left = ContinuousClock.now.duration(to: deadline).components
                timeout = min(timeout, Double(left.seconds) + Double(left.attoseconds) / 1e18)
                guard timeout > 0 else { break }
            }
            result = run(["print", "\(domain)/\(label)"], timeout)
            guard result.timedOut, let deadline, ContinuousClock.now < deadline else { break }
            Thread.sleep(forTimeInterval: 0.05)
        } while true
        return result
    }

    func loaded(domain: String, label: String, deadline: ContinuousClock.Instant? = nil) throws -> Bool {
        let result = inspect(domain: domain, label: label, deadline: deadline)
        if !result.timedOut {
            if result.ok { return true }
            if result.text.contains("Could not find service \"\(label)\"") ||
                (domain == agentDomain && result.text.contains("Could not find domain")) { return false }
        }
        throw LocalWebError(StoredMessage(domain == "system" ? "redmine.daemon-inspection-failed" : "redmine.agent-inspection-failed",
                                          domain, label, result.text.trimmingCharacters(in: .newlines)))
    }
}

extension LocalStack {
    public func redmineStatus(id: String) throws -> RedmineStatus {
        try locked {
            let (context, registered) = try redmineLocalOrRegisteredContext(id)
            var status = try redmineStatus(context, registered: registered)
            // Receipt labels are only needed in the dashboard, not in CLI status JSON.
            status.backupSourceMacs = nil
            return status
        }
    }

    public func redmineSharedHistory(id: String, creationID: UUID) -> RedmineSharedHistory {
        do {
            let context = try redmineContext(id)
            guard context.creationId == creationID else { throw CreationMismatch() }
            if context.site.redmineTrial != nil { return .init(generations: [], heads: [], issues: []) }
            return try RedmineGenerationStore(context: context).sharedHistory(verifyFormat: true)
        } catch {
            return .init(generations: [], heads: [], issues: [redacted(error.localizedDescription)])
        }
    }

    public func redmineStatusForDashboard(id: String, expectedCreationID: UUID? = nil,
                                           sharedHistory: RedmineSharedHistory? = nil,
                                           previousStatus: RedmineStatus? = nil) throws -> RedmineStatus {
        try locked {
            let settings = try dashboardLocalSettings()
            let access = dashboardRegistration(settings).0
            let context: RedmineContext
            if access.hasRegistry {
                let current = try redmineLocalOrRegisteredContext(id)
                guard current.registered else { throw CreationMismatch() }
                context = current.context
            } else {
                guard access != .mismatch else { throw LocalWebError(StoredMessage("redmine.shared-registry-unavailable")) }
                context = try dashboardInstallation(id, settings: settings)
            }
            if let expectedCreationID, expectedCreationID != context.creationId { throw CreationMismatch() }
            var status = try redmineStatus(context, registered: access.hasRegistry,
                sharedHistory: access.hasRegistry ? sharedHistory : nil, previousStatus: access.hasRegistry ? previousStatus : nil)
            status.temporaryData?.removeAll { $0.reason == RedmineWork.Issue.busy.rawValue }
            if status.temporaryData?.isEmpty == true { status.temporaryData = nil }
            return status
        }
    }

    // Runtime observation never takes the operation lock or scans backup generations.
    public func redmineRuntimeForDashboard(id: String) throws -> RedmineDashboardRuntime {
        let context: RedmineContext
        do { context = try redmineLocalOrRegisteredContext(id).context }
        catch {
            guard redmineOnly else { throw error }
            context = try dashboardShutdownContext(id)
        }
        let journal = entryIsMissing(context.files.root) ? nil : try RedmineContext.readLocalJournal(context.files)
        let inactive = try context.unregistrationStatus() != nil
        let recovery = !entryIsMissing(context.restoreJournal)
        let runtime = try redmineRuntime(context, journal: journal, inactive: inactive, recovery: recovery)
        let live = runtime.supervisor != nil || !runtime.services.isEmpty
        let loaded = !inactive && !live && !entryIsMissing(context.agentFile)
            ? try agentLoaded(context) : runtime.retrying
        return RedmineDashboardRuntime(installed: journal?.stage == .complete, responding: runtime.responding,
                                       startupFailure: runtime.failure, hasLiveProcesses: live,
                                       agentLoaded: loaded, recoveryRequired: recovery,
                                       mariaDBRunning: runtime.services[RedmineService.mariadb.rawValue] != nil,
                                       scope: runtime.scope, supervisorRunning: runtime.supervisor != nil,
                                       startupRetrying: runtime.retrying, stopFailed: runtime.stopFailed,
                                       scopeOperationState: scopeOperation(context)?.state,
                                       closureUnverified: runtime.closureUnverified,
                                       components: redmineComponents(context, journal: journal,
                                           responding: runtime.responding, active: live || loaded,
                                           unavailable: inactive || recovery))
    }

    // Observe the dedicated database without taking locks or checking service readiness.
    public func redmineDedicatedMariaDBRunning(id: String) throws -> Bool {
        let (context, _) = try redmineLocalOrRegisteredContext(id)
        return ownedRedmineProcess(.mariadb, in: context) != nil
    }

    private func ownedRedmineProcess(_ service: RedmineService, in context: RedmineContext) -> ProcessIdentity? {
        owned(readRecord(service.rawValue, context.files))
    }

    private func redmineRuntime(_ context: RedmineContext, journal: RedmineJournal?, inactive: Bool, recovery: Bool)
        throws -> (services: [String: Int32], supervisor: Int32?, configuration: RedmineLANConfiguration?,
                   failure: String?, responding: Bool, scope: RedmineScope?, stopFailed: Bool, closureUnverified: Bool, retrying: Bool) {
        let processes = Dictionary(uniqueKeysWithValues: RedmineService.allCases.compactMap {
            service in ownedRedmineProcess(service, in: context).map { (service.rawValue, $0.pid) }
        })
        // A previous receipt or startup failure may be precisely what
        // recovery cannot read. It must not hide a verified retrying agent.
        if !inactive, let retry = verifiedStartupRetry(context) {
            return (processes, retry.process.pid, nil, nil, false, nil, false, false, true)
        }
        let supervisor = inactive ? (try? supervisorProcesses(context).first) : try supervisorProcesses(context).first
        let failed = context.waitingAgent
        let ack = try supervisor.flatMap { $0 == failed ? nil : try context.acknowledgement(for: $0) }
        let configuration = try ack?.scope == .db && ack?.webClosureUnverified != true
            ? nil : activeRedmineRuntime(context)?.configuration
        let direct = readRecord(RedmineSupervisorMode.direct.record, context.files)
        let stopping = supervisor != nil && direct?.process == supervisor && direct?.transition == .stopping
        let failure = try (stopping ? direct?.errorMessage?.display : nil) ?? redmineStartupFailure(context)?.display ?? ack?.failure?.display
        let responding = failure == nil && !inactive && !recovery && (journal.map {
            redmineResponding(context, journal: $0, lan: configuration == nil ? $0.legacyLAN : configuration?.binding)
        } ?? false)
        let scope = supervisor.flatMap { process -> RedmineScope? in
            if stopping { return nil }
            if let ack { return ack.webClosureUnverified == true ? nil : ack.scope }
            for mode in [RedmineSupervisorMode.agent, .direct, .daemon] {
                if let record = readRecord(mode.record, context.files), record.process == process, record.scopeProtocol != nil { return nil }
            }
            return entryIsMissing(context.scopeCheckpoint) && entryIsMissing(context.scopeAccepted) && responding ? .full : nil
        }
        return (processes, supervisor?.pid, configuration, failure, responding, scope, stopping && direct?.errorMessage != nil, ack?.webClosureUnverified == true, false)
    }

    private func redmineStatus(_ context: RedmineContext, registered: Bool, sharedHistory: RedmineSharedHistory? = nil,
                               previousStatus: RedmineStatus? = nil) throws -> RedmineStatus {
        let unregistration = try context.unregistrationStatus()
        let inactive = unregistration != nil
        let recovery = !entryIsMissing(context.restoreJournal)
        let journal = entryIsMissing(context.files.root) ? nil : try RedmineContext.readLocalJournal(context.files)
        if !recovery { try journal?.verifyLocalWorkspace(context) }
        let store = RedmineGenerationStore(context: context)
        try? RedmineRunHistory.reconcile(context, state: try? RedmineCalendarState.read(context), now: Date())
        let runs = try? RedmineRunHistory.read(context)
        // A CLI save or publication can invalidate the dashboard's local receipt cache.
        let cached = previousStatus.flatMap { previous -> RedmineStatus? in
            guard let runs, previous.localRoot == layout.root, previous.backupRuns?.creationID == context.creationId,
                  previous.backupRuns?.runs.first?.id == runs.runs.first?.id else { return nil }
            return previous
        }
        let localPending = try cached == nil ? store.localRecords(in: store.pending, pending: true, toleratingInvalid: true) : []
        let pending = cached?.pendingGenerations ?? localPending.map(\.generation)
        let published = try cached == nil ? store.localRecords(in: store.receipts, pending: false) : []
        let history: RedmineSharedHistory
        if context.site.redmineTrial != nil {
            history = .init(generations: [], heads: [], issues: [])
        } else {
            history = sharedHistory ?? (registered ? try? store.sharedHistory(verifyFormat: true) : nil)
                ?? .init(generations: [], heads: [], issues: [coreText("redmine.backup-storage-unavailable")])
        }
        let runtime = try redmineRuntime(context, journal: journal, inactive: inactive, recovery: recovery)
        let configuration = journal.map { RedmineConfiguration(context: context, journal: $0) }
        let connected = !inactive && !recovery && (configuration.map { RedmineDatabase(configuration: $0).ownsSchema() } ?? false)
        let responding = runtime.responding
        let active = responding ? (runtime.configuration ?? journal.map {
            RedmineLANConfiguration(settings: $0.savedLAN, interface: nil, interfaceLabel: nil, binding: $0.legacyLAN)
        }) : nil
        var status = RedmineStatus(site: context.site.id, version: journal?.version ?? context.site.redmine?.version ?? "", localRoot: layout.root,
                             sharedRoot: context.settings.sharedRoot, dataDirectory: context.files.data,
                             database: context.database, databaseSocket: context.databaseSocket.path,
                             databaseConnected: connected, phpSocket: "", ports: journal?.ports,
                             lan: journal?.savedLAN.savedManual, lanSettings: journal?.savedLAN,
                             activeLAN: active, activeWebURL: responding ? journal.map { redmineURL($0.ports.web) } : nil,
                             activeLANURL: active?.url, lanChangesPending: runtime.configuration.map {
                                 $0.settings != journal?.savedLAN || ($0.passwordIssue != nil && journal?.savedLAN.enabled == true)
                             } ?? false,
                             startupFailure: runtime.failure,
                             webURL: inactive ? nil : journal.map { redmineURL($0.ports.web) },
                             databaseAdminURL: nil,
                             installationStage: journal.map { String(describing: $0.stage) },
                             initialLocale: journal?.locale,
                             importedFromBackup: journal.map(redmineImportedFromBackup) ?? false,
                             launchdLabel: context.label, agentInstalled: !entryIsMissing(context.agentFile),
                             agentLoaded: inactive ? ((try? agentLoaded(context)) ?? false) : try agentLoaded(context), supervisorPID: runtime.supervisor, services: runtime.services,
                             components: redmineComponents(context, journal: journal, responding: responding,
                                 active: runtime.supervisor != nil || !runtime.services.isEmpty,
                                 unavailable: inactive || recovery),
                             responding: responding, pendingGenerations: pending, availableGenerations: history.generations,
                             generationHeads: history.heads, hasGenerationBranches: history.heads.count > 1,
                             generationIssues: history.issues,
                             lastLocalSaveAt: cached?.lastLocalSaveAt ?? (pending + published.map(\.generation)).map(\.createdAt).max(),
                             lastPublishedAt: cached?.lastPublishedAt ?? published.compactMap(\.publishedAt).max(), restoreRecoveryRequired: recovery,
                             unregistration: unregistration)
        let temporary = RedmineWork.scan(context, cleanup: false, previous: previousStatus?.temporaryData)
        status.temporaryData = temporary.isEmpty ? nil : temporary
        if runtime.retrying { status.startupRetrying = true }
        status.backupRuns = runs
        var macs = cached?.backupSourceMacs ?? [:]
        let recent = Set(runs?.runs.compactMap(\.generationID) ?? [])
        for receipt in localPending + published where recent.contains(receipt.generation.id) {
            if let mac = receipt.sourceMac, !mac.isEmpty { macs[receipt.generation.id] = mac }
        }
        status.backupSourceMacs = macs
        status.trial = context.site.redmineTrial
        status.scope = runtime.scope
        status.backupKeepOverride = try? redmineBackupKeepOverride(creationID: context.creationId)
        status.prunedGenerations = history.prunedGenerations
        status.pruningGenerations = history.pruningGenerations
        status.legacyGenerationIDs = history.legacyGenerationIDs
        if let journal, journal.stage == .complete {
            status.saveStatus = try? RedmineSaveStatus.read(context)
            if let previousStatus = cached {
                status.localRestoreGeneration = previousStatus.localRestoreGeneration
                status.localVerifiedGenerations = previousStatus.localVerifiedGenerations
            }
            else {
                let retained = try store.localRecords(in: store.retained, pending: true, toleratingInvalid: true)
                let local = (pending + retained.map(\.generation)).filter { generation in
                    guard let source = try? store.localArchive(generation.id) else { return false }
                    let archive = store.archive(source.folder, generation.id)
                    return (try? RedmineBackupManifest.verifyForListing(source.record, archive: archive)) != nil
                }
                status.localVerifiedGenerations = local
                status.localRestoreGeneration = local.max { $0.createdAt < $1.createdAt }
            }
        }
        if let operation = scopeOperation(context) {
            status.scopeOperation = operation.generation
            status.scopeOperationState = operation.state
        }
        do { status.users = try adminUsers("redmine:" + context.site.id) }
        catch {
            status.users = [coreText("dbAdmin.usage-unverified")]
            status.usageReason = error.localizedDescription
        }
        if status.scope == .full { status.users?.append("Redmine") }
        return status
    }

    private func scopeOperation(_ context: RedmineContext) -> (generation: UUID, state: String)? {
        let accepted = try? context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted)
        let requested = try? context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest)
        let uncertain = try? context.unresolvedScopeRequest()
        // Observation never retires records. Preserve the existing compatibility
        // and unconfirmed states while a supervisor is actively processing work.
        let failed = context.waitingAgent
        if let parents = try? supervisorProcesses(context), parents.allSatisfy({ $0 == failed }) {
            let unconfirmed = try? context.scopeRecord(RedmineScopeRequest.self, at: context.uncertainScopeFile)
            let requests = [accepted, requested, unconfirmed].compactMap { $0 }
            guard let live = requests.first(where: { $0.matches(context) && $0.isLive }) else { return nil }
            return (live.generation, live == accepted ? "applying" : "pending")
        }
        if let pending = accepted ?? requested, pending.matches(context) {
            return (pending.generation, uncertain == pending ? "unconfirmed" : (accepted == nil ? "pending" : "applying"))
        } else if let uncertain {
            return (uncertain.generation, "unconfirmed")
        }
        return nil
    }

    public func redmineLANCandidates(id: String) throws -> RedmineLANNetwork {
        try locked {
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try requireNoRedmineRestore(context)
            _ = try requireInstalledRedmine(context)
            return try RedmineLANNetwork.current()
        }
    }

    @discardableResult
    public func configureRedmineLAN(id: String, lan: RedmineLAN?) throws -> Bool {
        try configureRedmineLAN(id: id) { settings in
            settings.enabled = lan != nil
            if let lan {
                settings.mode = .manual
                settings.manual = lan
            }
        }
    }

    /// Returns whether a running or starting supervisor will apply the settings on its next start.
    @discardableResult
    public func configureRedmineLAN(id: String, expectedCreationID: UUID? = nil,
                                    edit: (inout RedmineLANSettings) throws -> Void) throws -> Bool {
        try locked {
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            if let expectedCreationID, context.creationId != expectedCreationID { throw CreationMismatch() }
            try requireNoRedmineRestore(context)
            var journal = try requireInstalledRedmine(context)
            let previous = journal.savedLAN
            var settings = previous
            try edit(&settings)
            try context.checkTrialLAN(settings)
            var disabled = previous
            disabled.enabled = false
            if settings == disabled {
                // A failed or unverified supervisor does not prevent turning off
                // the saved LAN setting. Stopping still requires ownership checks.
                journal.savedLAN = disabled
                try writeRedmineJournal(journal, context: context)
                return (try? (!supervisorProcesses(context).isEmpty || agentLoaded(context))) ?? true
            }
            let running = try !supervisorProcesses(context).isEmpty || agentLoaded(context)
            let reserved = try reservedRedminePorts(except: id, settings: context.settings)
            if settings.mode == .automatic,
               settings.automaticPort.map(redmineAutomaticPorts.contains) != true, settings.enabled || settings != previous {
                let address = (try? RedmineLANNetwork.current().select(settings.interface))?.address ?? "127.0.0.1"
                settings.automaticPort = try allocateUnusedRedminePorts(count: 1, excluding:
                    reserved.union(journal.ports.all).union(settings.reservedPorts), address: address)[0]
            }
            try settings.validate(ports: journal.ports)
            try validateRedminePorts(settings.reservedPorts.subtracting(previous.reservedPorts).sorted(), excluding: reserved)
            if !running, settings.enabled, !previous.enabled, !redmineImportedFromBackup(journal) {
                try verifyRedmineLANPassword(context, journal: journal)
            }
            journal.savedLAN = settings
            try writeRedmineJournal(journal, context: context)
            return running
        }
    }

    #if DEBUG
    @TaskLocal static var stoppedPasswordProbe: (@Sendable (RedmineContext) throws -> Void)?
    @TaskLocal static var startSupervisorFixture: (@Sendable (RedmineContext, RedmineSupervisorMode) throws -> Void)?
    @TaskLocal static var startHeldDatabase: (@Sendable (RedmineContext, UUID) throws -> Void)?
    #endif

    public func verifyRedmineLANPassword(id: String, expectedCreationID: UUID? = nil) throws {
        try locked {
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            if let expectedCreationID, context.creationId != expectedCreationID { throw CreationMismatch() }
            try requireNoRedmineRestore(context)
            let journal = try requireInstalledRedmine(context)
            if !redmineImportedFromBackup(journal) {
                try verifyRedmineLANPassword(context, journal: journal)
            }
        }
    }

    private func verifyRedmineLANPassword(_ context: RedmineContext, journal: RedmineJournal) throws {
        let configuration = RedmineConfiguration(context: context, journal: journal)
        let database = RedmineDatabase(configuration: configuration)
        func verifyPassword(socket: URL? = nil) throws {
            guard database.ownsSchema(socket: socket) else { throw CreationMismatch() }
            if let issue = redmineAdminPasswordIssue(schema: context.database, query: { database.query($0, socket: socket) }) {
                guard database.ownsSchema(socket: socket) else { throw CreationMismatch() }
                throw LocalWebError(issue.message)
            }
        }
        let supervisors = try supervisorProcesses(context)
        if !supervisors.isEmpty {
            guard supervisors.count == 1, let supervisor = supervisors.first,
                  let ack = try context.acknowledgement(for: supervisor), ack.scope == .full,
                  ack.failure == nil, ack.webClosureUnverified != true,
                  ownedRedmineProcess(.mariadb, in: context) == ack.database else { throw CreationMismatch() }
            try withDatabaseSocketPin(context.databaseSocket, process: ack.database) { try verifyPassword(socket: $0) }
            guard try supervisorProcesses(context) == supervisors,
                  try context.acknowledgement(for: supervisor) == ack,
                  ownedRedmineProcess(.mariadb, in: context) == ack.database else { throw CreationMismatch() }
            return
        }
        try withLocalLock(at: context.supervisorLock, wait: false) {
            try requireRedmineStopped(context)
            try context.prepareRuntime()
            try retireStoppedRedmineChildrenLocked(context)
            #if DEBUG
            if let probe = Self.stoppedPasswordProbe { return try probe(context) }
            #endif
            let termination = RedmineTermination()
            let result = Result {
                try startRedmineDB(configuration, termination: termination)
                try verifyPassword()
            }
            try cleanRedmineChildren(context)
            try result.get()
        }
    }

    public func redmineLogs(id: String, service: RedmineLogService) throws -> String {
        try locked {
            let (context, _) = try redmineLocalOrRegisteredContext(id)
            return try redmineLogTail(context, service: service)
        }
    }

    private func redmineLogTail(_ context: RedmineContext, service: RedmineLogService) throws -> String {
        guard !entryIsMissing(context.files.root) else { return coreText("stack.no-logs-yet") }
        try requireRedminePrivate(context.files.logs, mode: 0o700, type: S_IFDIR)
        var secrets = try ["read", "maintenance", "app", "rails", "cookie"].compactMap { name -> String? in
            guard !entryIsMissing(context.secrets.appending(path: name)) else { return nil }
            return try readRedmineSecret(name, context: context)
        }
        if !entryIsMissing(context.cipherKey) {
            try requireRedminePrivate(context.secrets, mode: 0o700, type: S_IFDIR)
            secrets.append(try readRedmineCipherKey(context.cipherKey))
        }
        let names: [String] = switch service {
        case .supervisor: ["launchd", RedmineSupervisorMode.direct.record]
        case .httpd: ["apache"]
        default: [service.rawValue]
        }
        var tails: [String] = []
        for name in names {
            let path = context.files.log(name)
            let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if fd < 0, errno == ENOENT { continue }
            guard fd >= 0 else { throw LocalWebError(StoredMessage("redmine.log-unavailable")) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw LocalWebError(StoredMessage("redmine.log-unavailable"))
            }
            let end = try handle.seekToEnd()
            // Drop a partial first line before displaying the tail.
            let start = end > 65_536 ? end - 65_536 : 0
            try handle.seek(toOffset: start)
            let bytes = try handle.read(upToCount: 65_536) ?? Data()
            let first = start == 0 ? bytes.startIndex : bytes.firstIndex(of: 10).map { bytes.index(after: $0) } ?? bytes.endIndex
            // A service might be writing the last line while the file is read.
            guard let last = bytes.lastIndex(of: 10), first <= last else { continue }
            var tail = String(decoding: bytes[first...last], as: UTF8.self)
            for secret in secrets {
                tail = tail.replacingOccurrences(of: secret, with: coreText("stack.redacted"))
            }
            if !tail.isEmpty { tails.append(tail) }
        }
        return tails.isEmpty ? coreText("stack.no-logs-yet") : tails.joined(separator: "\n")
    }

    public func startRedmine(id: String, expectedCreationID: UUID? = nil, executable: URL) throws {
        try locked {
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            if let expectedCreationID, context.creationId != expectedCreationID { throw CreationMismatch() }
            try context.requireStartableRedmineTrial()
            let active = try recoverRedmineRestoreLocked(context, executable: nil)
            try startRedmineLocked(active, executable: executable)
        }
    }

    func startRedmineLocked(_ context: RedmineContext, executable: URL, launchd: RedmineLaunchd = .live) throws {
        try context.requireRedmineRegistered()
        let journal = try requireInstalledRedmine(context)
        if try !supervisorProcesses(context).isEmpty || agentLoaded(context, launchd: launchd) {
            if let process = try supervisorProcesses(context).first, try context.acknowledgement(for: process)?.scope == .db {
                if let block = try redmineDatabasePermissions("redmine:" + context.site.id).startBlock { throw LocalWebError(block) }
                try changeRedmineScope(context, to: .full)
            }
            try waitForRedmine(context, journal: journal)
            return
        }
        try preflightStoppedRedmine(context, journal: journal, launchd: launchd)
        try launchRedmineAndWait(context, journal: journal, executable: executable, launchd: launchd)
    }

    func launchRedmineAndWait(_ context: RedmineContext, journal: RedmineJournal, executable: URL,
                              launchd: RedmineLaunchd = .live) throws {
        let directChild: RedmineDirectChild?
        var issued: RedmineScopeRequest?
        let agentFile = launchd.agentFile(context)
        if !entryIsMissing(agentFile) {
            try verifyAgentFile(context, file: agentFile)
            try context.persistAgentScope(.full)
            #if DEBUG
            if let launch = Self.startSupervisorFixture { return try launch(context, .agent) }
            #endif
            try launchctl(["bootstrap", agentDomain, agentFile.path], launchd: launchd)
            directChild = nil
        } else {
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                                              previous: nil, scope: .full, supervisor: nil, database: nil)
            try context.writeScope(request, to: context.scopeRequest)
            issued = request
            #if DEBUG
            if let launch = Self.startSupervisorFixture {
                try launch(context, .direct)
                return try cancelUnacceptedStart()
            }
            #endif
            let process = try spawn(RedmineSupervisorMode.direct.record, executable: executable,
                                    arguments: supervisorArguments(context, mode: .direct), layout: context.files,
                                    environment: commandEnvironment, databaseAdminIntent: request.generation)
            directChild = RedmineDirectChild(process)
        }
        func cancelUnacceptedStart() throws {
            guard let issued else { return }
            try withLocalLock(at: context.scopeLock, deadline: .now + .seconds(6)) {
                if try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest) == issued {
                    try removeRedmineRecord(context.scopeRequest)
                }
            }
        }
        do { try waitForRedmine(context, journal: journal, directChild: directChild, launchd: launchd) }
        catch let startupError {
            var failure = StoredMessage(startupError)
            do {
                try cancelUnacceptedStart()
                try stopRedmine(context, launchd: launchd)
            }
            catch { failure = .localized("redmine.startup-and-cleanup-failed", [failure, StoredMessage(error)]) }
            if directChild?.exitFailure() != nil, (try? redmineStartupFailure(context)) == nil {
                // Preserve the diagnostic for the next dashboard refresh.
                try? recordRedmineStartupFailure(LocalWebError(failure), context: context)
            }
            throw LocalWebError(failure)
        }
        try cancelUnacceptedStart()
    }

    public func restartRedmine(id: String, expectedCreationID: UUID? = nil, executable: URL) throws {
        try locked {
            let initial = try redmineContext(id)
            try initial.requireRedmineRegistered()
            if let expectedCreationID, initial.creationId != expectedCreationID { throw CreationMismatch() }
            try initial.requireStartableRedmineTrial()
            let context = try recoverRedmineRestoreLocked(initial, executable: nil)
            if let process = try supervisorProcesses(context).first, try context.acknowledgement(for: process)?.scope == .db {
                try startRedmineLocked(context, executable: executable)
                return
            }
            _ = try stopRedmineSite(context)
            try startRedmineLocked(context, executable: executable)
        }
    }

    // Observation and Stop may use the local workspace when the registry is unavailable.
    // Never use this context to start a site, publish, or recover a restore.
    private func dashboardShutdownContext(_ id: String) throws -> RedmineContext {
        let settings = try dashboardLocalSettings()
        if let registered = try redmineRegistrationIfReadable(id, settings: settings) {
            guard let local = try redmineShutdownContext(id, localSettings: settings),
                  local.creationId == registered.creationId else { throw CreationMismatch() }
            let journal = try RedmineContext.readLocalJournal(local.files)
            guard journal.sharedRoot == settings.sharedRoot,
                  try FolderIdentity(settings.sharedRoot) == journal.sharedIdentity else { throw CreationMismatch() }
            return local
        }
        return try dashboardInstallation(id, settings: settings)
    }

    @discardableResult
    public func stopRedmine(id: String, expectedCreationID: UUID? = nil) throws -> RedmineStopResult {
        try locked {
            let context: RedmineContext
            if let expectedCreationID {
                context = try dashboardShutdownContext(id)
                guard context.creationId == expectedCreationID else { throw CreationMismatch() }
            } else {
                guard let local = try redmineShutdownContext(id) else {
                    throw LocalWebError(StoredMessage("redmine.supervisor-shutdown-unverified"))
                }
                context = local
            }
            if try context.unregistrationStatus() != nil { return .unregistration(coreText("redmine.unregister-in-progress")) }
            if expectedCreationID != nil {
                try requireNoBackupRestore(id)
                guard entryIsMissing(context.restoreJournal) else { throw LocalWebError(StoredMessage("redmine.restore-needs-recovery")) }
            }
            let active = try expectedCreationID == nil ? recoverRedmineRestoreLocked(context, executable: nil) : context
            return try stopRedmineSite(active).map(RedmineStopResult.database) ?? .stopped
        }
    }

    private func stopRedmineSite(_ context: RedmineContext) throws -> String? {
        let id = "redmine:" + context.site.id
        if try stopRetryingAgent(context) || releaseFailedRedmineAgent(context) { return nil }
        if !entryIsMissing(context.holdFile) || !entryIsMissing(context.temporaryBackupDB),
           owned(readRecord("mariadb", context.files)) == nil, try supervisorProcesses(context).isEmpty {
            try withLocalLock(at: context.supervisorLock, wait: false) {
                try requireRedmineStopped(context)
                try retireStoppedRedmineChildrenLocked(context)
            }
        }
        let users = try currentAdminUsersForControl(id)
        let lastWebActivity = (try? redmineOwnedProcess("puma", files: context.files)) != nil ? Date() : nil
        func recordWebStop() {
            guard let lastWebActivity else { return }
            do {
                var status = try RedmineSaveStatus.read(context)
                status.lastWebStoppedAt = lastWebActivity
                try status.write(context)
            } catch {
                Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                    .error("Could not record the Redmine web stop: \(error.localizedDescription, privacy: .private)")
            }
        }
        if !users.isEmpty {
            let parents = try supervisorProcesses(context)
            let ack = try parents.count == 1 ? context.acknowledgement(for: parents[0]) : nil
            let retry = ack?.webClosureUnverified == true ? ack : nil
            let permissions = try redmineDatabasePermissions(id, retryingClosure: retry)
            guard permissions.canConnect, permissions.canStart else {
                throw LocalWebError(permissions.startBlock ?? permissions.connectionBlock ?? coreText("dbAdmin.identity"))
            }
            try changeRedmineScope(context, to: .db, expecting: retry)
            recordWebStop()
            return coreText("dbAdmin.kept", users.joined(separator: ", "))
        }
        try stopRedmine(context, explicitStop: true)
        recordWebStop()
        return nil
    }

    func launchRedmineDatabase(_ context: RedmineContext, executable: URL, generation: UUID) throws {
        try context.requireRegularRedmineSite()
        let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: generation,
                                          previous: nil, scope: .db, supervisor: nil, database: nil)
        try requireRedmineStopped(context)
        guard try !RedmineLaunchd.live.daemonPresent(context) else { throw LocalWebError(StoredMessage("redmine.scope-daemon")) }
        let probe = command(executable, ["--home", layout.root.path, "redmine", "scope-protocol"], timeout: 5)
        guard probe.ok, probe.text.trimmingCharacters(in: .whitespacesAndNewlines) == "2" else {
            throw LocalWebError(StoredMessage("redmine.scope-unsupported"))
        }
        try context.writeScope(request, to: context.scopeRequest)
        let process = try spawn(RedmineSupervisorMode.direct.record, executable: executable,
                                arguments: supervisorArguments(context, mode: .direct), layout: context.files,
                                environment: commandEnvironment, databaseAdminIntent: generation)
        let child = RedmineDirectChild(process)
        do {
            try waitForScopeRequest(context, request: request, process: process, timeout: 40, childExited: { child.exitFailure() != nil })
        } catch let error as RedmineScopeUncertain { throw error } catch {
            let cleanup = Result {
                // A failed/slow bootstrap belongs to this exact spawn.
                if try redmineSupervisor(.direct, context: context) == process {
                    _ = signalOwned(process, SIGTERM)
                    guard eventually(seconds: 38, { child.exitFailure() != nil }) else {
                        throw LocalWebError(StoredMessage("redmine.supervisor-shutdown-unverified"))
                    }
                }
            }
            var primary = StoredMessage(error)
            do { primary = try redmineStartupFailure(context) ?? primary }
            catch { primary = .localized("operation.cleanup-also-failed", [primary, StoredMessage(error)]) }
            try rethrowAfterCleanup(LocalWebError(primary)) { try cleanup.get() }
        }
    }

    public func registerRedmineAgent(id: String, executable: URL) throws {
        try locked {
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            let journal = try requireInstalledRedmine(context)
            if try agentLoaded(context) {
                try verifyAgentFile(context)
                if let process = try redmineSupervisor(.agent, context: context), try context.acknowledgement(for: process)?.scope == .db { return }
                try waitForRedmine(context, journal: journal, registering: true)
                return
            }
            try recoverStoppedRedmineForMaintenance(context)
            try requireRedmineMaintenanceAccess(id)
            try requireRedmineStopped(context)
            try preflightStoppedRedmine(context, journal: journal)
            let plist = try redminePlist(context, executable: executable, mode: .agent)
            let parent = context.agentFile.deletingLastPathComponent()
            if entryIsMissing(parent) { try directory(parent, privateAccess: true) }
            try requireRealDirectory(parent)
            let wasInstalled = !entryIsMissing(context.agentFile)
            if wasInstalled { try verifyAgentFile(context) }
            do { try writeRedminePrivate(plist, to: context.agentFile, privateParent: false) }
            catch { throw LocalWebError(StoredMessage("redmine.agent-write-failed", context.agentFile.path, error.localizedDescription)) }
            do {
                try context.persistAgentScope(.full)
                try launchctl(["bootstrap", agentDomain, context.agentFile.path])
                try waitForRedmine(context, journal: journal, registering: true)
            } catch {
                try stopRedmine(context)
                if !wasInstalled { try removeIfPresent(context.agentFile) }
                throw error
            }
        }
    }

    public func unregisterRedmineAgent(id: String) throws {
        try unregisterRedmineAgent(id: id, agentDirectory: RedmineContext.agentDirectory)
    }

    func unregisterRedmineAgent(id: String, agentDirectory: URL) throws {
        try locked {
            guard let context = try redmineShutdownContext(id) else { return }
            let launchd = RedmineLaunchd(agentDirectory: agentDirectory, daemonDirectory: RedmineLaunchd.live.daemonDirectory,
                                         run: RedmineLaunchd.live.run)
            _ = try releaseFailedRedmineAgent(context, launchd: launchd)
            try requireDatabaseAdminReleased("redmine:" + id)
            try unregisterRedmineAgent(context, launchd: launchd)
        }
    }

    func unregisterRedmineAgent(_ context: RedmineContext, launchd: RedmineLaunchd) throws {
        let agentFile = launchd.agentFile(context)
        let installed = !entryIsMissing(agentFile)
        if installed { try verifyAgentFile(context, file: agentFile) }
        if try agentLoaded(context, launchd: launchd) {
            let root = try shutdownRoot(context)
            let parent = try redmineSupervisor(.agent, context: context)
            try verifyLoadedAgent(context, launchd: launchd, parent: parent)
            try self.launchctl(["bootout", "\(agentDomain)/\(context.label)"], launchd: launchd)
            try waitForRedmineShutdown(context, targets: Set([parent].compactMap { $0 }), root: root, launchd: launchd)
        } else if let process = try redmineSupervisor(.agent, context: context) {
            let root = try shutdownRoot(context)
            _ = signalOwned(process, SIGTERM)
            try waitForRedmineShutdown(context, targets: [process], root: root, launchd: launchd)
        }
        if installed { try removeIfPresent(agentFile) }
    }

    public func redmineDaemonPlan(id: String, executable: URL, plistSource: URL) throws -> RedmineDaemonPlan {
        try locked {
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            _ = try requireInstalledRedmine(context)
            let installed = "/Library/LaunchDaemons/\(context.label).plist"
            let target = "system/\(context.label)"
            let plist = try redminePlist(context, executable: executable, mode: .daemon)
            return RedmineDaemonPlan(plist: plist, installationCommands: [
                "/usr/bin/plutil -lint \(shellQuote(plistSource.path))",
                "sudo /usr/bin/install -o root -g wheel -m 0644 \(shellQuote(plistSource.path)) \(shellQuote(installed))",
                "sudo /usr/bin/plutil -lint \(shellQuote(installed))",
                "sudo /bin/launchctl bootstrap system \(shellQuote(installed))",
                "sudo /bin/launchctl print \(shellQuote(target))",
            ], removalCommands: RedmineLaunchd.live.daemonRemovalCommands(context.label))
        }
    }

    public func superviseRedmine(id: String, mode rawMode: String) throws {
        guard let mode = RedmineSupervisorMode(rawValue: rawMode), geteuid() != 0 else {
            throw LocalWebError(StoredMessage("redmine.invalid-supervisor-mode"))
        }
        let termination = RedmineTermination()
        let context = try redmineContext(id)
        try withLocalLock(at: context.supervisorLock, wait: false) {
            try context.requireRedmineRegistered()
            if mode != .direct { try context.requireRegularRedmineSite() }
            try requireNoRedmineRestore(context, forSupervisor: true)
            _ = try requireInstalledRedmine(context)
            guard let current = identity(getpid()) else { throw LocalWebError(StoredMessage("redmine.supervisor-identity-unverified")) }
            defer { if mode == .agent { context.clearStartupRetry(current) } }
            if mode != .direct {
                guard prepareAutomaticRedmineStart(context, mode: mode, current: current, termination: termination,
                                                  wait: termination.wait(upTo:), waitUntilRequested: termination.waitUntilRequested)
                else { return }
            }
            guard !termination.requested else { return }
            let initial = try initialRedmineScope(context, mode: mode, process: current)
            try publishSupervisor(context, mode: mode)
            if mode == .agent { context.clearStartupRetry(current) }
            try removeRedmineRecord(context.failedSupervisorFile)
            var candidate: RedmineLANConfiguration?
            var resolved: RedmineLANConfiguration?
            var beganChildren = false
            let webChildren = RedmineWebChildren()
            do {
                var scope = initial.scope
                var generation = initial.generation
                repeat {
                    if termination.requested { break }
                    var journal = try requireInstalledRedmine(context)
                    if scope == .full {
                        guard let prepared = try retryRedminePreflight(
                            mode: mode, termination: termination, wait: termination.wait(upTo:),
                            load: {
                                try context.requireRedmineRegistered()
                                try requireNoRedmineRestore(context, forSupervisor: true)
                                return try requireInstalledRedmine(context)
                            },
                            preflight: { try preflightRedmine(context, journal: $0, active: candidate) },
                            recordFailure: { try recordRedmineStartupFailure($0, context: context) }
                        ) else { break }
                        journal = prepared.0
                        candidate = prepared.1
                        resolved = candidate
                    }
                    try removeRedmineRecord(context.failedSupervisorFile)
                    try context.prepareMissingDatabaseSocketDirectory(journal)
                    let config = RedmineConfiguration(context: context, journal: journal, lanBinding: resolved?.binding)
                    try removeRedmineRecord(context.startupFailureFile)
                    var confirmed: RedmineScopeAcknowledgement?
                    do {
                        let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile)
                        if let hold {
                            guard hold.creationId == context.creationId, hold.data == journal.dataIdentity else { throw CreationMismatch() }
                        }
                        try startRedmineDB(config, termination: termination, adminIntent: hold?.intent,
                                           beforeSpawn: {
                            try self.closeDatabaseAdminBeforeRedmineStart(context)
                            if scope == .db {
                                try self.verifyRedmineDatabaseBootstrap(context, journal: journal)
                                if mode == .direct { try self.requireDatabaseScopeRequest(context, generation: generation) }
                            }
                            beganChildren = true
                        })
                        if let candidate, scope == .full {
                            resolved = try startScopedWeb(config, candidate: candidate, process: current, termination: termination, children: webChildren)
                        } else {
                            guard RedmineDatabase(configuration: config).ownsSchema() else { throw CreationMismatch() }
                        }
                        guard let database = owned(readRecord("mariadb", context.files)) else { throw CreationMismatch() }
                        var ack = RedmineScopeAcknowledgement(site: id, creationId: context.creationId,
                            generation: generation, scope: scope, supervisor: current, database: database)
                        if mode == .direct {
                            guard let initial = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted),
                                  initial.generation == generation else { throw CreationMismatch() }
                        }
                        let staleBackup = try publishRedmineServiceGeneration(context, mode: mode, ack: ack)
                        if mode == .direct {
                            try removeRedmineRecord(context.scopeAccepted)
                        }
                        defer { confirmed = ack }
                        try superviseScope(context, mode: mode, staleBackup: staleBackup, ack: &ack, candidate: &candidate, resolved: &resolved,
                                           termination: termination, children: webChildren)
                        break
                    } catch is RedmineChildExited where mode != .direct && !termination.requested {
                        guard let confirmed else { throw CreationMismatch() }
                        let stored = try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck)
                        let checkpoint = try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeCheckpoint)
                        let disk = stored == checkpoint ? stored : nil
                        let policy = try mode == .agent ? initialRedmineScope(context, mode: mode, process: current).scope : nil
                        scope = redmineRetryScope(confirmed, disk: disk, agentPolicy: policy)
                        try cleanRedmineChildren(context, closingSupervisor: true, confirmed: confirmed, webChildren: webChildren)
                        beganChildren = false
                        try removeRedmineRecord(context.scopeAck)
                        generation = UUID()
                        termination.wait(upTo: 2)
                    }
                } while !termination.requested
            } catch let startupError {
                var failure = redmineStartupMessage(startupError, resolved: resolved)
                func recordCleanupFailure(_ cleanup: Error) throws {
                    failure = .localized("redmine.startup-and-cleanup-failed", [failure, StoredMessage(cleanup)])
                    do {
                        try recordRedmineStartupFailure(LocalWebError(failure), context: context)
                        // Retain both causes for the requester after the runtime ack is retired.
                        if var ack = try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck),
                           ack.stopping == true, ack.supervisor == current, ack.creationId == context.creationId,
                           ack.site == id, ack == (try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeCheckpoint)) {
                            ack.failure = failure
                            try context.publishScope(ack)
                        }
                    } catch {
                        throw LocalWebError(.localized("operation.cleanup-also-failed", [failure, StoredMessage(error)]))
                    }
                }
                if !termination.requested {
                    do { try recordRedmineStartupFailure(LocalWebError(failure), context: context) }
                    catch {
                        let recording = LocalWebError(.localized("operation.cleanup-also-failed", [failure, StoredMessage(error)]))
                        try rethrowAfterCleanup(recording) {
                            try finishSupervisor(context, mode: mode, clean: beganChildren, webChildren: webChildren, stopping: termination.requested)
                        }
                    }
                }
                if mode != .direct && !termination.requested {
                    // KeepAlive must not restart a failed job before its controller boots it out.
                    if beganChildren {
                        do {
                            try cleanRedmineChildren(context, closingSupervisor: true, webChildren: webChildren)
                            try verifyClosedRedmineWeb(context)
                            beganChildren = false
                        } catch { try recordCleanupFailure(error) }
                    }
                    if mode == .agent {
                        try context.writeScope(current, to: context.failedSupervisorFile)
                    }
                    termination.waitUntilRequested()
                }
                do { try finishSupervisor(context, mode: mode, clean: beganChildren, webChildren: webChildren, stopping: termination.requested) }
                catch {
                    try recordCleanupFailure(error)
                    throw LocalWebError(failure)
                }
                if !termination.requested { throw LocalWebError(failure) }
                return
            }
            try finishSupervisor(context, mode: mode, clean: beganChildren, webChildren: webChildren, stopping: termination.requested)
        }
    }

    // Run before publishing this job's receipt, outside the network retry loop.
    func prepareAutomaticRedmineStart(_ context: RedmineContext, mode: RedmineSupervisorMode, current: ProcessIdentity,
                                      termination: RedmineTermination, now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                      wait: (TimeInterval) -> Void, waitUntilRequested: () -> Void) -> Bool {
        let deadline = now() + 60
        guard !termination.requested else { return false }
        do {
            var announced = false
            try recoverAutomaticRedmineStart(context, mode: mode) {
                guard !termination.requested else { throw CancellationError() }
                let remaining = deadline - now()
                guard remaining > 0 else { return false }
                if mode == .agent, !announced {
                    let retry = try RedmineStartupRetry(site: context.site.id, creationId: context.creationId,
                        root: FolderIdentity(context.files.root), process: current, deadline: deadline)
                    try context.writeScope(retry, to: context.startupRetryFile)
                    announced = true
                }
                wait(min(5, remaining))
                guard !termination.requested else { throw CancellationError() }
                return true
            }
            guard !termination.requested else { throw CancellationError() }
            try removeRedmineRecord(context.startupFailureFile)
            return true
        } catch {
            if mode == .agent { context.clearStartupRetry(current) }
            guard !termination.requested else { return false }
            // Never exit into a KeepAlive loop, even if recording the
            // refusal fails. Leave earlier evidence for the controller.
            if mode == .agent {
                let file = entryIsMissing(context.failedSupervisorFile)
                    ? context.failedSupervisorFile : context.waitingAgentFile
                if entryIsMissing(file) || (try? context.scopeRecord(ProcessIdentity.self, at: file))
                    .map({ serviceProcessState($0) == .stopped }) == true {
                    try? context.writeScope(current, to: file)
                }
            }
            waitUntilRequested()
            return false
        }
    }

    func recoverAutomaticRedmineStart(_ context: RedmineContext, mode: RedmineSupervisorMode,
                                      retry: () throws -> Bool = { false }) throws {
        while true {
            do {
                try retireStoppedRedmineChildrenLocked(context, owner: .supervisor(mode))
                return
            } catch {
                if try retry() { continue }
                let failure = mode == .daemon
                    ? LocalWebError(.joined([StoredMessage(error), StoredMessage("redmine.stop-daemon")], separator: " "))
                    : error
                try recordRedmineStartupFailure(failure, context: context)
                throw failure
            }
        }
    }

    private func publishSupervisor(_ context: RedmineContext, mode: RedmineSupervisorMode) throws {
        guard let current = identity(getpid()) else { throw LocalWebError(StoredMessage("redmine.supervisor-identity-unverified")) }
        let processes = try supervisorProcesses(context)
        guard processes.allSatisfy({ $0 == current }) else {
            throw LocalWebError(StoredMessage("redmine.supervisor-already-running"))
        }
        let launch = mode == .direct ? readRecord(mode.record, context.files) : nil
        try encode(ServiceRecord(process: current, transition: .starting, error: nil,
                                 scopeProtocol: 2, acceptedGeneration: launch?.databaseAdminIntent,
                                 launchRoot: launch?.launchRoot), to: context.files.record(mode.record))
    }

    private func finishSupervisor(_ context: RedmineContext, mode: RedmineSupervisorMode, clean: Bool, webChildren: RedmineWebChildren, stopping: Bool) throws {
        while clean {
            do {
                try cleanRedmineChildren(context, closingSupervisor: true, webChildren: webChildren)
                try verifyClosedRedmineWeb(context)
                break
            } catch {
                // Keep the parent/child relationship intact across a failed direct
                // stop. A new, verified stop clears this generation's failure.
                guard stopping, mode == .direct, let process = identity(getpid()),
                      var record = readRecord(mode.record, context.files), record.process == process else { throw error }
                record.transition = .stopping
                record.errorMessage = StoredMessage(error)
                try encode(record, to: context.files.record(mode.record))
                repeat {
                    Thread.sleep(forTimeInterval: 0.075)
                    if let retry = readRecord(mode.record, context.files), retry.process == process,
                       retry.transition == .stopping, retry.errorMessage == nil { break }
                } while true
            }
        }
        // The controller reads these two files together when deciding whether a
        // request was accepted or cancelled. Retire them under the same lock.
        try withLocalLock(at: context.scopeLock, deadline: .now + .seconds(6)) {
            if let request = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted),
               request.supervisor == identity(getpid()) || request.previous == nil {
                if try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest) == request {
                    try removeRedmineRecord(context.scopeRequest)
                }
                try removeRedmineRecord(context.scopeAccepted)
            }
            try removeRedmineRecord(context.scopeAck)
        }
        // Keep the listener record for the controller's final closure check.
        try removeRedmineRecord(context.failedSupervisorFile)
        try removeRedmineRecord(context.files.record(mode.record))
    }

    private func preflightStoppedRedmine(_ context: RedmineContext, journal: RedmineJournal, launchd: RedmineLaunchd = .live) throws {
        try withLocalLock(at: context.supervisorLock, wait: false) {
            do {
                try prepareStoppedRedmineStart(context, launchd: launchd)
                try removeRedmineRecord(context.startupFailureFile)
                _ = try preflightRedmine(context, journal: journal)
            }
            catch {
                try recordRedmineStartupFailure(error, context: context)
                throw error
            }
        }
    }

    // Mutation entry points call this under the root lock, after checking
    // the operation's site/transaction identity and before reading stale scope.
    @discardableResult
    func recoverStoppedRedmineForMaintenance(_ context: RedmineContext, lease: RedmineSaveLease? = nil,
                                             launchd: RedmineLaunchd = .live) throws -> Bool {
        guard !entryIsMissing(context.files.run), try supervisorProcesses(context).isEmpty,
              !RedmineService.allCases.contains(where: { owned(readRecord($0.rawValue, context.files)) != nil })
        else { return false }
        return try withLocalLock(at: context.supervisorLock, wait: false) {
            try retireStoppedRedmineChildrenLocked(context, launchd: launchd, lease: lease)
        }
    }

    func prepareStoppedRedmineStart(_ context: RedmineContext, launchd: RedmineLaunchd = .live) throws {
        guard try supervisorProcesses(context).isEmpty, try !agentLoaded(context, launchd: launchd),
              try !launchd.daemonActive(context) else { throw LocalWebError(StoredMessage("redmine.stop-supervisor-first")) }
        try retireStoppedRedmineChildrenLocked(context, launchd: launchd)
        try requireDatabaseAdminReleased("redmine:" + context.site.id)
    }

    private func preflightRedmine(_ context: RedmineContext, journal: RedmineJournal, active: RedmineLANConfiguration? = nil) throws -> RedmineLANConfiguration {
        try context.prepareMissingDatabaseSocketDirectory(journal)
        try context.prepareRuntime()
        try closeDatabaseAdminBeforeRedmineStart(context)
        for child in RedmineService.allCases {
            guard entryIsMissing(context.files.record(child.rawValue)), entryIsMissing(context.files.pid(child.rawValue)) else {
                throw LocalWebError(StoredMessage("redmine.process-ownership-unverified", child.rawValue))
            }
        }
        return try preflightRedmineWeb(context, journal: journal, active: active)
    }

    private func preflightRedmineWeb(_ context: RedmineContext, journal: RedmineJournal, active: RedmineLANConfiguration? = nil) throws -> RedmineLANConfiguration {
        let reserved = try reservedRedminePorts(except: context.site.id, settings: context.settings)
        if context.site.redmineTrial != nil || journal.testSite == true {
            guard !journal.savedLAN.enabled, active?.binding == nil else {
                throw LocalWebError(StoredMessage("redmine.trial.lan"))
            }
        }
        let resolved = try active ?? resolveRedmineLAN(journal.savedLAN)
        do {
            try validateRedminePorts(journal.ports.all + [resolved.binding?.port].compactMap { $0 }, excluding: reserved)
            try journal.ports.all.forEach { try Endpoint.tcp($0).checkUnused() }
            if let lan = resolved.binding { try Endpoint.tcp(lan.port, address: lan.address).checkUnused() }
            try RedmineSoftware(settings: context.settings).check()
        } catch {
            throw LocalWebError(redmineStartupMessage(error, resolved: resolved))
        }
        return resolved
    }

    func probeRestoredRedmine(_ context: RedmineContext, termination: RedmineTermination) throws {
        func checkCancellation() throws {
            guard !termination.requested else { throw LocalWebError(StoredMessage("redmine.restore-interrupted")) }
        }
        try withLocalLock(at: context.supervisorLock, wait: false) {
            try checkCancellation()
            let journal = try requireInstalledRedmine(context)
            let active = try preflightRedmine(context, journal: journal)
            let config = RedmineConfiguration(context: context, journal: journal, lanBinding: active.binding)
            try prepareRedmineWeb(config)
            try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
            let result = Result {
                // Once MariaDB has spawned, wait for its socket before honoring
                // cancellation. Temporary DB shutdown must verify that socket.
                try startRedmineDB(config, termination: RedmineTermination(handleSignals: false),
                                   beforeSpawn: checkCancellation)
                try checkCancellation()
                guard RedmineDatabase(configuration: config).ownsSchema() else { throw CreationMismatch() }
                let probe = redmineRailsCommand(["runner", """
                    require 'rack/mock'
                    response = Rack::MockRequest.new(Rails.application).get('/login', 'HTTP_HOST' => 'localhost')
                    abort unless response.status == 200
                    """], config: config, termination: termination)
                guard probe.ok else { throw LocalWebError(StoredMessage("redmine.restored-health-check-failed")) }
            }
            try cleanRedmineChildren(context, workspace: journal)
            try result.get()
        }
    }

    private func requireRedmineStopped(_ context: RedmineContext) throws {
        guard try !agentLoaded(context), try supervisorProcesses(context).isEmpty else {
            throw LocalWebError(StoredMessage("redmine.stop-supervisor-first"))
        }
    }

    @discardableResult
    func releaseFailedRedmineAgent(_ context: RedmineContext, launchd: RedmineLaunchd = .live) throws -> Bool {
        guard let failed = context.waitingAgent else {
            if !entryIsMissing(context.failedSupervisorFile), try redmineSupervisor(.agent, context: context) != nil {
                throw CreationMismatch()
            }
            return false
        }
        let root = try shutdownRoot(context)
        #if DEBUG
        let launchd = Self.quitLaunchd?(context) ?? launchd
        #endif
        // The waiting job owns the supervisor lock. Keep scope and DB
        // reservations through bootout, then reacquire normally after exit.
        guard try retireStoppedRedmineChildrenLocked(context, owner: .waitingAgent(failed), launchd: launchd) else {
            throw CreationMismatch()
        }
        try waitForRedmineShutdown(context, targets: [failed], root: root, launchd: launchd, retireOnly: true)
        return true
    }

    func managedStopExpectation(_ context: RedmineContext, database: ProcessIdentity) throws -> RedmineStopExpectation {
        let modes = try [RedmineSupervisorMode.direct, .agent, .daemon].compactMap { mode in
            try redmineSupervisor(mode, context: context).map { (mode, $0) }
        }
        guard modes.count == 1, let (mode, parent) = modes.first, mode != .daemon,
              entryIsMissing(context.scopeRequest), entryIsMissing(context.scopeAccepted),
              let ack = try context.acknowledgement(for: parent), ack.scope == .db, ack.database == database else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        try verifyClosedRedmineWeb(context)
        try requireDatabasePeer(context.databaseSocket, process: database)
        return RedmineStopExpectation(mode: mode, ack: ack)
    }

    fileprivate func verifyLoadedAgent(_ context: RedmineContext, launchd: RedmineLaunchd, parent: ProcessIdentity?, deadline: ContinuousClock.Instant? = nil) throws {
        let reason = LocalWebError(StoredMessage("redmine.agent-job-unverified"))
        let file = launchd.agentFile(context)
        guard !entryIsMissing(file) else { throw reason }
        let arguments = try verifyAgentFile(context, file: file)
        try verifyLoadedJob(context, launchd: launchd, domain: agentDomain, file: file, arguments: arguments,
                            parent: parent, deadline: deadline)
        guard try redmineSupervisor(.agent, context: context) == parent else { throw reason }
    }

    func verifyLoadedJob(_ context: RedmineContext, launchd: RedmineLaunchd, domain: String, file: URL,
                         arguments: [String], parent: ProcessIdentity?, deadline: ContinuousClock.Instant? = nil) throws {
        let reason = LocalWebError(StoredMessage(domain == "system" ? "redmine.quit-daemon" : "redmine.agent-job-unverified"))
        let result = launchd.inspect(domain: domain, label: context.label, deadline: deadline)
        let lines = result.text.components(separatedBy: .newlines)
        // launchctl prints top-level properties with one tab, argv with two.
        guard result.ok, !result.timedOut, lines.first == domain + "/" + context.label + " = {",
              lines.filter({ $0.hasPrefix("\tpath = ") }) == ["\tpath = " + file.path],
              let start = lines.firstIndex(of: "\targuments = {"),
              let end = lines[(start + 1)...].firstIndex(of: "\t}"),
              Array(lines[(start + 1)..<end]) == arguments.map({ "\t\t" + $0 }) else { throw reason }
        let pids = lines.filter { $0.hasPrefix("\tpid = ") }
        if let parent {
            guard let program = arguments.first, canonical(URL(fileURLWithPath: program)) == canonical(URL(fileURLWithPath: parent.executable)),
                  pids == ["\tpid = " + String(parent.pid)],
                  identity(parent.pid) == parent else { throw reason }
        } else {
            guard pids.isEmpty, lines.contains("\tstate = not running") else { throw reason }
        }
    }

    private func verifiedStartupRetry(_ context: RedmineContext, launchd: RedmineLaunchd = .live) -> RedmineStartupRetry? {
        guard let retry = context.startupRetry else { return nil }
        #if DEBUG
        let launchd = Self.quitLaunchd?(context) ?? launchd
        #endif
        let file = launchd.agentFile(context)
        guard let arguments = try? verifyAgentFile(context, file: file),
              (try? verifyLoadedJob(context, launchd: launchd, domain: agentDomain, file: file,
                                    arguments: arguments, parent: retry.process)) != nil,
              context.startupRetry == retry else { return nil }
        return retry
    }

    // The agent holds the supervisor lock during recovery. Boot out the
    // verified job first, then use the normal stopped-child checks under lock.
    func stopRetryingAgent(_ context: RedmineContext, launchd: RedmineLaunchd = .live) throws -> Bool {
        guard let retry = context.startupRetry else { return false }
        #if DEBUG
        let launchd = Self.quitLaunchd?(context) ?? launchd
        #endif
        try context.requireRedmineRegistered()
        try requireNoRedmineRestore(context)
        guard try redmineSupervisor(.daemon, context: context) == nil,
              try redmineSupervisor(.direct, context: context) == nil,
              try !databaseAdminWebUses("redmine:" + context.site.id) else { throw CreationMismatch() }
        guard verifiedStartupRetry(context, launchd: launchd) == retry else {
            // Recovery can hand off to the regular receipt during inspection.
            if try redmineSupervisor(.agent, context: context) == retry.process { return false }
            throw LocalWebError(StoredMessage("redmine.agent-job-unverified"))
        }
        try launchctl(["bootout", "\(agentDomain)/\(context.label)"], launchd: launchd)
        try waitForRedmineShutdown(context, targets: [retry.process], root: retry.root, launchd: launchd, retireOnly: true)
        guard try !agentLoaded(context, launchd: launchd) else { throw LocalWebError(StoredMessage("redmine.agent-job-unverified")) }
        context.clearStartupRetry(retry.process)
        return true
    }

    func stopRedmine(_ context: RedmineContext, launchd: RedmineLaunchd = .live, releasingHold: Bool = false,
                     expecting expected: RedmineStopExpectation? = nil, explicitStop: Bool = false) throws {
        if explicitStop, !releasingHold, expected == nil, try stopRetryingAgent(context, launchd: launchd) { return }
        if !releasingHold, expected == nil, try releaseFailedRedmineAgent(context, launchd: launchd) { return }
        let deadline = ContinuousClock.now + .seconds(38)
        var released: RedmineDatabaseHold?
        if releasingHold {
            guard try !databaseAdminWebUses("redmine:" + context.site.id) else {
                throw LocalWebError(StoredMessage("dbAdmin.in-use", "phpMyAdmin"))
            }
            if let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile) {
                guard let process = owned(readRecord("mariadb", context.files)), hold.matches(context, database: process) else { throw CreationMismatch() }
                released = hold
            }
        } else { try requireDatabaseAdminReleased("redmine:" + context.site.id) }
        let root = try shutdownRoot(context)
        do {
            while true {
                guard try shutdownRoot(context) == root else { throw CreationMismatch() }
                if try redmineSupervisor(.daemon, context: context) != nil {
                    throw LocalWebError(StoredMessage("redmine.stop-daemon"))
                }
                var targets = Set<ProcessIdentity>()
                for mode in [RedmineSupervisorMode.direct, .agent] {
                    if let process = try redmineSupervisor(mode, context: context) { targets.insert(process) }
                }
                if try launchd.loaded(domain: agentDomain, label: context.label, deadline: deadline) {
                    guard expected?.mode != .direct else { throw LocalWebError(StoredMessage("redmine.agent-job-unverified")) }
                    let parent = try redmineSupervisor(.agent, context: context)
                    try verifyLoadedAgent(context, launchd: launchd, parent: parent, deadline: deadline)
                    if let parent { targets.insert(parent) }
                    if let expected {
                        guard try managedStopExpectation(context, database: expected.ack.database) == expected else { throw CreationMismatch() }
                    }
                    if released != nil { try removeRedmineRecord(context.holdFile) }
                    try self.launchctl(["bootout", "\(agentDomain)/\(context.label)"], launchd: launchd)
                } else {
                    let supervisors = try [RedmineSupervisorMode.direct, .agent].compactMap { mode in
                        try redmineSupervisor(mode, context: context).map { (mode, $0) }
                    }
                    targets.formUnion(supervisors.map(\.1))
                    if let expected {
                        guard expected.mode == .direct, supervisors.map(\.1) == [expected.ack.supervisor],
                              try managedStopExpectation(context, database: expected.ack.database) == expected else { throw CreationMismatch() }
                    }
                    if released != nil { try removeRedmineRecord(context.holdFile) }
                    for (mode, process) in supervisors {
                        if mode == .direct, var record = readRecord(mode.record, context.files),
                           record.process == process, record.transition == .stopping, record.errorMessage != nil {
                            guard try redmineSupervisor(.direct, context: context) == process else { throw CreationMismatch() }
                            record.errorMessage = nil
                            try encode(record, to: context.files.record(RedmineSupervisorMode.direct.record))
                        } else {
                            guard try redmineSupervisor(mode, context: context) == process else { throw CreationMismatch() }
                            _ = signalOwned(process, SIGTERM)
                        }
                    }
                }
                do {
                    try waitForRedmineShutdown(context, targets: targets, root: root, deadline: deadline, explicitStop: explicitStop, launchd: launchd)
                    return
                } catch is RedmineSupervisorReplaced {
                    guard expected == nil, released == nil, ContinuousClock.now < deadline else { throw CreationMismatch() }
                    try requireDatabaseAdminReleased("redmine:" + context.site.id)
                }
            }
        } catch {
            if let released, (try? shutdownRoot(context)) == root, entryIsMissing(context.holdFile) {
                try context.writeScope(released, to: context.holdFile)
            }
            throw error
        }
    }

    func finishRejectedPromotion(_ context: RedmineContext, supervisor: ProcessIdentity) throws {
        // Direct mode is already exiting after it published the terminal failure. An agent
        // stays alive for KeepAlive and must be explicitly unloaded.
        let root = try shutdownRoot(context)
        if let agent = try redmineSupervisor(.agent, context: context) {
            guard agent == supervisor, try supervisorProcesses(context) == [agent] else { throw CreationMismatch() }
            try requireDatabaseAdminReleased("redmine:" + context.site.id)
            try verifyLoadedAgent(context, launchd: .live, parent: agent)
            try launchctl(["bootout", agentDomain + "/" + context.label], launchd: .live)
        }
        try waitForRedmineShutdown(context, targets: [supervisor], root: root)
    }

    private struct RedmineSupervisorReplaced: LocalizedError {
        var errorDescription: String? { coreText("redmine.supervisor-shutdown-unverified") }
    }

    private func shutdownRoot(_ context: RedmineContext) throws -> FolderIdentity {
        guard let root = try? FolderIdentity(context.files.root) else {
            throw LocalWebError(StoredMessage("redmine.supervisor-shutdown-unverified"))
        }
        return root
    }

    private func waitForRedmineShutdown(_ context: RedmineContext, targets: Set<ProcessIdentity>, root: FolderIdentity,
                                        deadline: ContinuousClock.Instant = .now + .seconds(38), explicitStop: Bool = false,
                                        launchd: RedmineLaunchd = .live, retireOnly: Bool = false) throws {
        while !targets.allSatisfy({ serviceProcessState($0) == .stopped }) {
            guard try shutdownRoot(context) == root else { throw CreationMismatch() }
            if let record = readRecord(RedmineSupervisorMode.direct.record, context.files),
               record.transition == .stopping, let error = record.errorMessage,
               let process = record.process, targets.contains(process), try redmineSupervisor(.direct, context: context) == process {
                throw LocalWebError(error)
            }
            guard ContinuousClock.now < deadline else {
                throw LocalWebError(StoredMessage("redmine.supervisor-shutdown-unverified"))
            }
            Thread.sleep(forTimeInterval: 0.075)
        }
        while true {
            guard try shutdownRoot(context) == root else { throw CreationMismatch() }
            guard try supervisorProcesses(context).isEmpty else { throw RedmineSupervisorReplaced() }
            do {
                try withLocalLock(at: context.supervisorLock, deadline: min(deadline, .now + .milliseconds(100))) {
                    guard try shutdownRoot(context) == root else { throw CreationMismatch() }
                    guard try supervisorProcesses(context).isEmpty else { throw RedmineSupervisorReplaced() }
                    try context.prepareRuntime()
                    if explicitStop {
                        // A user stop still refuses to target a reused PID.
                        for service in RedmineService.allCases {
                            if let recorded = readRecord(service.rawValue, context.files)?.process,
                               let live = identity(recorded.pid), live.start != recorded.start {
                                throw LocalWebError(StoredMessage("redmine.process-ownership-unverified", service.rawValue))
                            }
                        }
                    }
                    if !retireOnly, RedmineService.allCases.contains(where: { owned(readRecord($0.rawValue, context.files)) != nil }) {
                        try cleanRedmineChildren(context, explicitStop: explicitStop)
                    }
                    // Recovery checks the effective listeners before retiring
                    // activeLANFile. A second check would use the legacy binding.
                    if try !retireStoppedRedmineChildrenLocked(context, launchd: launchd) {
                        try verifyClosedRedmineWeb(context)
                    }
                }
                return
            } catch is LocalLockTimeout {
                guard ContinuousClock.now < deadline else { throw LocalWebError(StoredMessage("redmine.supervisor-shutdown-unverified")) }
                continue
            }
        }
    }

    func waitForRedmine(_ context: RedmineContext, journal: RedmineJournal, backupRequest: String? = nil,
                        registering: Bool = false) throws {
        try waitForRedmine(context, journal: journal, backupRequest: backupRequest, directChild: nil,
                           launchd: .live, registering: registering)
    }

    private func waitForRedmine(_ context: RedmineContext, journal: RedmineJournal, backupRequest: String? = nil,
                                directChild: RedmineDirectChild?, launchd: RedmineLaunchd, registering: Bool = false) throws {
        #if DEBUG
        let probe = backupRequest == nil ? nil : RedmineBackupProbe.response
        #else
        let probe: (() -> Bool)? = nil
        #endif
        let deadline = ContinuousClock.now + .seconds(probe == nil ? 90 : 0)
        repeat {
            // Registration is complete. Leave recovery to the verified job
            // and release the controller lock so Stop can run during the wait.
            if registering, verifiedStartupRetry(context, launchd: launchd) != nil { return }
            if let exit = directChild?.exitFailure() {
                throw LocalWebError((try? redmineStartupFailure(context)) ?? exit)
            }
            let runtime = try activeRedmineRuntime(context)
            let lan = runtime == nil ? journal.legacyLAN : runtime?.configuration.binding
            let responding = probe?() ?? redmineResponding(context, journal: journal, lan: lan)
            if let backupRequest,
               (try? String(contentsOf: context.backupResumeFailure, encoding: .utf8)) == backupRequest {
                throw LocalWebError(StoredMessage("redmine.backup-resume-failed"))
            }
            if backupRequest != nil, try supervisorProcesses(context).isEmpty {
                throw LocalWebError(StoredMessage("redmine.backup-supervisor-gone"))
            }
            if responding, let process = try supervisorProcesses(context).first {
                let scoped = [RedmineSupervisorMode.direct, .agent, .daemon].contains {
                    let record = readRecord($0.record, context.files)
                    return record?.process == process && record?.scopeProtocol == 2
                }
                if !scoped { return }
                if let ack = try context.acknowledgement(for: process), ack.scope == .full, ack.failure == nil { return }
            }
            if let failure = try redmineStartupFailure(context) { throw LocalWebError(failure) }
            if backupRequest == nil, directChild == nil, try !agentLoaded(context, launchd: launchd), try supervisorProcesses(context).isEmpty { break }
            Thread.sleep(forTimeInterval: backupRequest == nil ? 0.25 : 0.1)
        } while ContinuousClock.now < deadline
        if backupRequest != nil { throw LocalWebError(StoredMessage("redmine.backup-response-timeout")) }
        throw LocalWebError(StoredMessage("redmine.startup-not-ready", context.files.logs.path))
    }

    func supervisorProcesses(_ context: RedmineContext) throws -> [ProcessIdentity] {
        try [RedmineSupervisorMode.direct, .agent, .daemon].compactMap {
            try redmineSupervisor($0, context: context)
        }
    }

    private var agentDomain: String { RedmineLaunchd.live.agentDomain }

    func agentLoaded(_ context: RedmineContext, launchd: RedmineLaunchd = .live) throws -> Bool {
        try launchd.loaded(domain: agentDomain, label: context.label)
    }

    fileprivate func launchctl(_ arguments: [String], launchd: RedmineLaunchd = .live) throws {
        let result = launchd.run(arguments, 50)
        guard result.ok else {
            throw LocalWebError(StoredMessage("redmine.launchctl-failed", arguments.joined(separator: " "), result.text.trimmingCharacters(in: .newlines)))
        }
    }

    @discardableResult
    private func verifyAgentFile(_ context: RedmineContext, file: URL? = nil) throws -> [String] {
        let file = file ?? context.agentFile
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
        guard let plist = value as? [String: Any], plist["Label"] as? String == context.label,
              let args = plist["ProgramArguments"] as? [String],
              Array(args.dropFirst()) == supervisorArguments(context, mode: .agent) else { throw CreationMismatch() }
        return args
    }

    func supervisorArguments(_ context: RedmineContext, mode: RedmineSupervisorMode) -> [String] {
        ["--home", layout.root.path, "redmine", "supervise", "--site", context.site.id, "--mode", mode.rawValue]
    }

    func redminePlist(_ context: RedmineContext, executable: URL, mode: RedmineSupervisorMode) throws -> Data {
        guard geteuid() != 0 else { throw LocalWebError(StoredMessage("redmine.non-root-required")) }
        let binary = canonical(executable)
        guard fs.isExecutableFile(atPath: binary.path) else { throw LocalWebError(StoredMessage("redmine.cli-executable-missing")) }
        var values: [String: Any] = [
            "Label": context.label,
            "ProgramArguments": [binary.path] + supervisorArguments(context, mode: mode),
            "WorkingDirectory": context.files.root.path,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "ExitTimeOut": 40,
            "Umask": 0o077,
            "StandardOutPath": context.files.log("launchd").path,
            "StandardErrorPath": context.files.log("launchd").path,
        ]
        if mode == .agent { values["LocalWebScopeFormat"] = 1 }
        if mode == .daemon { values["UserName"] = NSUserName() }
        if let preferences = ProcessInfo.processInfo.environment["LOCALREDMINE_PREFERENCES_FILE"] {
            values["EnvironmentVariables"] = ["LOCALREDMINE_PREFERENCES_FILE": preferences]
        }
        return try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }
}

func redmineSupervisor(_ mode: RedmineSupervisorMode, context: RedmineContext) throws -> ProcessIdentity? {
    let file = context.files.record(mode.record)
    // A failed automatic recovery has not published over the old receipt.
    // Only accept a verified agent, and never shadow another live generation.
    if mode == .agent, let failed = context.waitingAgent,
       entryIsMissing(file) || readRecord(mode.record, context.files)?.process.map({ serviceProcessState($0) == .stopped }) == true {
        return failed
    }
    guard !entryIsMissing(file) else { return nil }
    let record: ServiceRecord
    do { record = try decode(ServiceRecord.self, from: file) }
    catch {
        // A supervisor may have removed the file between the existence check and read.
        if entryIsMissing(file) { return nil }
        throw LocalWebError(.joined([StoredMessage("redmine.supervisor-record-unverified", mode.record),
                                     StoredMessage("redmine.supervisor-recovery")], separator: " "))
    }
    guard let process = record.process else { return nil }
    switch checkRecordedSupervisor(process, home: context.home, site: context.site.id, mode: mode.rawValue) {
    case .running: return process
    case .stopped: return nil
    case .unknown:
        let path = changedSupervisorPath(process, home: context.home, site: context.site.id, mode: mode.rawValue)
        let guidance = path.map { StoredMessage("redmine.supervisor-moved", $0) }
            ?? StoredMessage("redmine.supervisor-recovery")
        throw LocalWebError(.joined([StoredMessage("redmine.supervisor-ownership-unverified", mode.record),
                                     guidance], separator: " "))
    }
}

func requireInstalledRedmine(_ context: RedmineContext) throws -> RedmineJournal {
    let journal = try context.journal()
    guard journal.stage == .complete, try hasRedmineMarker(context.app, journal: journal) else {
        throw LocalWebError(StoredMessage("redmine.installation-required"))
    }
    return journal
}

private func redmineURL(_ port: UInt16) -> URL {
    URL(string: "http://127.0.0.1:\(port)/")!
}

func redmineOwnedProcess(_ name: String, files: Layout) throws -> ProcessIdentity? {
    let file = files.record(name)
    guard !entryIsMissing(file) else { return nil }
    let record = try decode(ServiceRecord.self, from: file)
    guard let process = record.process else { return nil }
    switch serviceProcessState(process) {
    case .running: return process
    case .stopped: return nil
    case .unknown: throw LocalWebError(StoredMessage("redmine.process-ownership-unverified", name))
    }
}

private func redmineExecutable(_ service: RedmineService, context: RedmineContext) -> String {
    let software = RedmineSoftware(settings: context.settings)
    switch service {
    case .apache: return canonical(context.settings.httpd).path
    case .puma: return canonical(software.ruby).path
    case .mariadb: return canonical(software.mariaDBServer).path
    }
}

// Controllers take the supervisor lock before inspecting records. Supervisors
// and workspace owners already hold it for the entire operation.
enum RedmineRecoveryOwner {
    case controller
    case supervisor(RedmineSupervisorMode)
    case waitingAgent(ProcessIdentity)
    case workspace(RedmineJournal, restoring: RedmineJournal? = nil)
}

func retireStoppedRedmineChildren(_ context: RedmineContext, launchd: RedmineLaunchd = .live,
                                  afterRemoval: (URL) throws -> Void = { _ in }) throws {
    try LocalStack(home: context.home).withLocalLock(at: context.supervisorLock, wait: false) {
        _ = try retireStoppedRedmineChildrenLocked(context, launchd: launchd, afterRemoval: afterRemoval)
    }
}

@discardableResult
func retireStoppedRedmineChildrenLocked(_ context: RedmineContext, owner: RedmineRecoveryOwner = .controller,
                                       launchd: RedmineLaunchd = .live, lease: RedmineSaveLease? = nil,
                                       afterRemoval: (URL) throws -> Void = { _ in }) throws -> Bool {
    let stack = LocalStack(home: context.home)
    let files = context.files
    let modes: [RedmineSupervisorMode] = [.direct, .agent, .daemon]
    let requests = [context.scopeRequest, context.scopeAccepted, context.uncertainScopeFile]
    let services = RedmineService.allCases.flatMap { [files.pid($0.rawValue), files.record($0.rawValue)] }
    // Remove native PIDs before their identifying records. Every remaining
    // suffix is independently verifiable, even after a failed unlink.
    let supervisors = modes.map { files.record($0.record) }
    let retired = services + [context.holdFile, context.scopeAck] + requests
        + [context.failedSupervisorFile, context.waitingAgentFile] + supervisors + [context.temporaryBackupDB, context.activeLANFile]
    let kept = [context.scopeCheckpoint, context.agentPolicy, context.agentIntent, context.recoveredDBIntent]
    do {
        try requireRedminePrivate(files.run, mode: 0o700, type: S_IFDIR)
        // Automatic startup retries contention in its interruptible wait.
        let waitForScope: Bool
        if case .supervisor = owner { waitForScope = false } else { waitForScope = true }
        return try stack.withLocalLock(at: context.scopeLock, wait: waitForScope,
                                       deadline: waitForScope ? .now + .seconds(6) : nil) {
            func snapshot() throws -> [URL: Data] {
                var result: [URL: Data] = [:]
                for file in retired + kept where !entryIsMissing(file) {
                    var info = stat()
                    guard lstat(file.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                          info.st_nlink == 1, info.st_mode & 0o7000 == 0, info.st_size <= 65536 else { throw CreationMismatch() }
                    if services.contains(file) || supervisors.contains(file) {
                        guard info.st_mode & (file.pathExtension == "pid" ? 0o002 : 0o022) == 0 else { throw CreationMismatch() }
                    } else {
                        guard info.st_mode & 0o777 == 0o600 else { throw CreationMismatch() }
                    }
                    result[file] = try Data(contentsOf: file)
                }
                return result
            }
            let records = try snapshot()
            func read<T: Decodable>(_ type: T.Type, _ file: URL) throws -> T? {
                try records[file].map { try JSONDecoder().decode(type, from: $0) }
            }
            func stopped(_ process: ProcessIdentity?) throws {
                if let process, serviceProcessState(process) != .stopped { throw CreationMismatch() }
            }
            let parents = try stack.supervisorProcesses(context)
            let waiting: ProcessIdentity?
            if case .waitingAgent(let agent) = owner {
                guard parents == [agent], context.waitingAgent == agent else { throw CreationMismatch() }
                waiting = agent
            } else {
                waiting = nil
            }
            // Only supervisor references can name the verified job awaiting bootout.
            // Independently, this process may have launched a stopped temporary DB.
            func stoppedSupervisor(_ process: ProcessIdentity?, launchParent: Bool = false) throws {
                guard let process, process != waiting else { return }
                if launchParent, process == identity(getpid()) { return }
                try stopped(process)
            }
            var dbOnly = false
            for file in requests {
                guard let request = try read(RedmineScopeRequest.self, file) else { continue }
                guard request.matches(context) else { throw CreationMismatch() }
                if !request.expired, let requester = request.requester, serviceProcessState(requester) != .stopped {
                    throw LocalWebError(StoredMessage("redmine.scope-busy"))
                }
                try stoppedSupervisor(request.supervisor)
                try stopped(request.database)
                dbOnly = dbOnly || request.scope == .db
            }
            for file in [context.scopeAck, context.scopeCheckpoint] {
                guard let ack = try read(RedmineScopeAcknowledgement.self, file) else { continue }
                guard ack.version == 1, ack.creationId == context.creationId, ack.site == context.site.id else { throw CreationMismatch() }
                try stoppedSupervisor(ack.supervisor)
                try stopped(ack.database)
            }
            for file in [context.agentPolicy, context.agentIntent, context.recoveredDBIntent] {
                if let intent = try read(RedmineAgentStopIntent.self, file) {
                    _ = try intent.scope(in: context, session: nil)
                }
            }
            guard retired.contains(where: { records[$0] != nil }) else { return false }
            let journal = try RedmineContext.readLocalJournal(files)
            try journal.verifyLocalWorkspace(context)
            if !entryIsMissing(context.restoreJournal) {
                let tx = try readRedmineRestore(context)
                try stack.verifyRedmineRestoreWork(tx)
                _ = try redmineRestoreShutdownContext(context, original: tx.original,
                                                       incoming: tx.incoming ?? tx.previousRegistration)
            }
            switch owner {
            case .waitingAgent:
                guard journal.stage == .complete, try !launchd.daemonActive(context) else { throw CreationMismatch() }
                try stack.requireNoRedmineImport(context.site.id)
            case .supervisor(let mode):
                guard mode != .direct, let current = identity(getpid()), parents.allSatisfy({ $0 == current }) else {
                    throw CreationMismatch()
                }
                try requireNoRedmineRestore(context, forSupervisor: true)
                try stack.requireNoRedmineImport(context.site.id)
                guard journal.stage == .complete else { throw CreationMismatch() }
            case .controller, .workspace:
                guard parents.isEmpty, try !stack.agentLoaded(context, launchd: launchd),
                      try !launchd.daemonActive(context) else { throw CreationMismatch() }
                if case .workspace(let expected, let original) = owner {
                    guard journal == expected, journal.stage.rawValue >= RedmineJournal.Stage.dataDirectory.rawValue,
                          records[context.temporaryBackupDB] != nil else { throw CreationMismatch() }
                    try journal.verify(context, restoring: original)
                    try stack.verifyTemporaryImportOwner(context, journal: journal)
                } else {
                    guard journal.stage == .complete else { throw CreationMismatch() }
                    try stack.requireNoRedmineImport(context.site.id)
                }
            }
            for mode in modes {
                if let record = try read(ServiceRecord.self, files.record(mode.record)) {
                    guard let process = record.process, record.launchRoot == nil || record.launchRoot == journal.workspace else {
                        throw CreationMismatch()
                    }
                    try stoppedSupervisor(process)
                }
            }
            for file in [context.failedSupervisorFile, context.waitingAgentFile] {
                let receipt: ProcessIdentity?
                do { receipt = try read(ProcessIdentity.self, file) }
                catch { throw LocalWebError(StoredMessage("redmine.supervisor-record-unverified", file.lastPathComponent)) }
                try stoppedSupervisor(receipt)
            }
            try stoppedSupervisor(read(RedmineRuntimeLAN.self, context.activeLANFile)?.supervisor)
            for service in RedmineService.allCases {
                let name = service.rawValue
                let receipt = files.record(name), pid = files.pid(name)
                guard records[receipt] != nil || records[pid] != nil else { continue }
                let unknown = LocalWebError(StoredMessage("redmine.process-ownership-unverified", name))
                guard let record = try read(ServiceRecord.self, receipt), let old = record.process,
                      old.executable == redmineExecutable(service, context: context),
                      record.launchRoot == nil || record.launchRoot == journal.workspace,
                      record.dataDirectory == nil || record.dataDirectory == journal.dataIdentity,
                      serviceProcessState(old) == .stopped else { throw unknown }
                try stoppedSupervisor(record.launchParent, launchParent: true)
                if let native = records[pid] {
                    guard String(data: native, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == String(old.pid)
                    else { throw unknown }
                }
            }
            if let hold = try read(RedmineDatabaseHold.self, context.holdFile) {
                guard hold.creationId == context.creationId, hold.data == journal.dataIdentity else { throw CreationMismatch() }
                try stopped(hold.database)
            }
            if let marker = records[context.temporaryBackupDB], !marker.isEmpty { throw CreationMismatch() }
            if entryIsMissing(context.socketDirectory) { try RedmineContext.requireShortSocketBase() }
            else { try requireRedminePrivate(context.socketDirectory, mode: 0o700, type: S_IFDIR) }
            try stack.withDatabaseStartReservation(files.data) {
                func verifyIdle() throws {
                    try requireRedminePrivate(files.data, mode: 0o700, type: S_IFDIR)
                    try requireRealDirectory(files.data.appending(path: "mysql"))
                    guard journal.dataIdentity == (try FolderIdentity(files.data)), try hasRedmineMarker(files.data, journal: journal),
                          try FolderIdentity(files.root) == journal.workspace else { throw CreationMismatch() }
                    guard try !stack.databaseAdminWebUses("redmine:" + context.site.id),
                          try !databaseOperationIsActive(context.backupLock),
                          try lease?.run == FolderIdentity(files.run) ||
                            !databaseOperationIsActive(files.run.appending(path: ".save.lock")) else {
                        throw LocalWebError(StoredMessage("dbAdmin.maintenance"))
                    }
                    try stack.requireUnusedDatabaseFiles(files, socket: context.databaseSocket)
                    try verifyRedminePublicListenersClosed(context)
                    try Endpoint.tcp(journal.ports.puma).checkUnused()
                    guard try snapshot() == records, try RedmineContext.readLocalJournal(files) == journal,
                          try FolderIdentity(files.root) == journal.workspace, try FolderIdentity(files.data) == journal.dataIdentity
                    else { throw CreationMismatch() }
                }
                try verifyIdle()
                if let waiting {
                    try stack.verifyLoadedAgent(context, launchd: launchd, parent: waiting)
                    // launchctl can take seconds. Recheck under the same locks
                    // before signalling the job, with no writes in between.
                    try verifyIdle()
                    guard context.waitingAgent == waiting else { throw CreationMismatch() }
                    try stack.launchctl(["bootout", launchd.agentDomain + "/" + context.label], launchd: launchd)
                    return
                }
                if dbOnly && records[context.recoveredDBIntent] == nil {
                    let intent = RedmineAgentStopIntent(site: context.site.id, creationId: context.creationId, session: nil, requested: .db)
                    try context.writeScope(intent, to: context.recoveredDBIntent)
                }
                try Endpoint.unix(context.databaseSocket.path).checkUnused()
                for file in retired where records[file] != nil {
                    try removeRedmineRecord(file)
                    try afterRemoval(file)
                }
            }
            return true
        }
    } catch {
        if case .waitingAgent = owner { throw error }
        throw LocalWebError(.joined([StoredMessage(error), StoredMessage("redmine.stale-db-recovery")], separator: " "))
    }
}

// These handles live as long as the supervisor, independently of its on-disk receipts.
final class RedmineWebChildren {
    var generations: [RedmineService: ProcessIdentity] = [:]

    func verify(_ service: RedmineService, context: RedmineContext) throws {
        guard let expected = generations[service] else { return }
        let file = context.files.record(service.rawValue)
        if entryIsMissing(file) {
            guard serviceProcessState(expected) == .stopped else {
                throw LocalWebError(StoredMessage("redmine.process-ownership-unverified", service.rawValue))
            }
        } else {
            guard try decode(ServiceRecord.self, from: file).process == expected else {
                throw LocalWebError(StoredMessage("redmine.process-ownership-unverified", service.rawValue))
            }
        }
    }
}

func cleanRedmineWorkspace(_ context: RedmineContext, restoring original: RedmineJournal? = nil) throws {
    try LocalStack(home: context.home).withLocalLock(at: context.supervisorLock, wait: false) {
        // A rolled-back candidate may already contain swapped data. Only
        // consult its install journal when there is a temporary DB to recover.
        let journal = try entryIsMissing(context.temporaryBackupDB) ? nil : RedmineContext.readLocalJournal(context.files)
        try journal?.verify(context, restoring: original)
        try cleanRedmineChildren(context, workspace: journal, restoring: original)
    }
}

func cleanRedmineChildren(_ context: RedmineContext, closingSupervisor: Bool = false, confirmed: RedmineScopeAcknowledgement? = nil,
                          webChildren: RedmineWebChildren? = nil, explicitStop: Bool = false,
                          workspace: RedmineJournal? = nil, restoring original: RedmineJournal? = nil,
                          lease: RedmineSaveLease? = nil) throws {
    let stack = LocalStack(home: context.home)
    let target = "redmine:" + context.site.id
    if !closingSupervisor, !RedmineService.allCases.contains(where: { owned(readRecord($0.rawValue, context.files)) != nil }) {
        try retireStoppedRedmineChildrenLocked(context, owner: workspace.map { .workspace($0, restoring: original) } ?? .controller, lease: lease)
        return
    }
    let ack = try confirmed ?? (closingSupervisor ? context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck) : nil)
    var verified: ProcessIdentity?
    if let ack, let supervisor = identity(getpid()), ack.supervisor == supervisor,
       ack.version == 1, ack.site == context.site.id, ack.creationId == context.creationId {
        let record = readRecord("mariadb", context.files)
        if ack.matches(context, supervisor: supervisor) {
            verified = ack.database
        } else if record?.process == ack.database,
                  record?.launchRoot == (try FolderIdentity(context.files.root)),
                  record?.dataDirectory == (try FolderIdentity(context.files.data)),
                  serviceProcessState(ack.database) == .stopped {
            // The DB can die before its supervisor. Its receipt still identifies the
            // generation whose Web and hold must be retired before the next spawn.
            verified = ack.database
        }
    }
    if let verified { try stack.closeAdminWebForSupervisor(context, database: verified) }
    if try stack.databaseAdminWebUses(target) { throw LocalWebError(StoredMessage("dbAdmin.in-use", "phpMyAdmin")) }
    if !entryIsMissing(context.files.record("mariadb")), let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile) {
        guard let verified, hold.matches(context, database: verified) else {
            throw LocalWebError(StoredMessage("dbAdmin.in-use", coreText("dbAdmin.hold")))
        }
    }
    var failures: [String] = []
    for service in RedmineService.allCases.reversed() {
        if service == .mariadb, !failures.isEmpty { break }
        do {
            try webChildren?.verify(service, context: context)
            try stopRedmineChild(service, context: context, explicitStop: explicitStop)
        }
        catch { failures.append(error.localizedDescription) }
    }
    guard failures.isEmpty else { throw LocalWebError(failures.joined(separator: "\n")) }
    try removeRedmineRecord(context.files.health)
    try removeRedmineRecord(context.temporaryBackupDB)
}

enum RedmineChildStopObservation {
    case settling, exited, owned(ProcessIdentity)
}

func verifiedRedmineChildForStop(until deadline: ContinuousClock.Instant, reason: LocalWebError,
                                 observe: () throws -> RedmineChildStopObservation) throws -> ProcessIdentity? {
    while true {
        switch try observe() {
        case .exited: return nil
        case .owned(let child):
            guard ContinuousClock.now <= deadline else { throw reason }
            return child
        case .settling:
            guard ContinuousClock.now < deadline else { throw reason }
            Thread.sleep(forTimeInterval: 0.05)
            guard ContinuousClock.now < deadline else { throw reason }
        }
    }
}

// The positive ownership checks above the signal use the native exact matchers.
// Inspect only argv (never the trailing environment) to distinguish an explicit
// foreign config from an unavailable argument list or a title being rewritten.
private func redmineArgumentsIdentifyOtherSite(pid: Int32, option: String, path: String) -> Bool {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    var limit: Int32 = 0
    var length = MemoryLayout.size(ofValue: limit)
    guard sysctlbyname("kern.argmax", &limit, &length, nil, 0) == 0, limit > 4 else { return false }
    var size = Int(limit)
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return false }
    let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    guard argc > 0, let endOfPath = bytes[4..<size].firstIndex(of: 0) else { return false }
    var offset = endOfPath + 1
    while offset < size, bytes[offset] == 0 { offset += 1 }
    var previous = ""
    for index in 0..<argc {
        guard offset < size, let end = bytes[offset..<size].firstIndex(of: 0), end > offset else { break }
        let arg = String(decoding: bytes[offset..<end], as: UTF8.self)
        if index == 0, option == "--pidfile", arg.hasPrefix("puma "), arg.hasSuffix("]"),
           let tag = arg.range(of: " [/", options: .backwards) {
            let rackup = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "config/redmine.ru").path
            return arg[tag.lowerBound...] != " [\(rackup)]"
        }
        if previous == option, arg.hasPrefix("/") { return arg != path }
        if option.hasSuffix("="), arg.hasPrefix(option + "/") { return arg != option + path }
        previous = arg
        offset = end + 1
    }
    return false
}

func stopRedmineChild(_ service: RedmineService, context: RedmineContext) throws {
    try stopRedmineChild(service, context: context, explicitStop: false)
}

// A different CLI cannot waitid a supervisor's orphan. Prove the original
// fork-gate parent against the confirmed scope and check kernel reparenting.
// All ordinary executable and configuration checks still follow.
private func verifyRedmineOrphan(_ service: RedmineService, context: RedmineContext,
                                record: ServiceRecord, child: ProcessIdentity) throws {
    let files = context.files
    let unknown = LocalWebError(StoredMessage("redmine.process-ownership-unverified", service.rawValue))
    let journal = try RedmineContext.readLocalJournal(files)
    try journal.verifyLocalWorkspace(context)
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, child.pid]
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    guard let parent = record.launchParent, serviceProcessState(parent) == .stopped,
          let ack = try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck),
          ack == (try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeCheckpoint)),
          ack.version == 1, ack.site == context.site.id, ack.creationId == context.creationId,
          ack.supervisor == parent, parent.start <= child.start,
          record.launchRoot == journal.workspace, child.executable == redmineExecutable(service, context: context),
          pidMatches(service, files: files), owned(record) == child,
          sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
          info.kp_proc.p_pid == child.pid, info.kp_eproc.e_ppid == 1, getpgid(child.pid) == child.pid
    else { throw unknown }
    if service == .mariadb {
        guard ack.database == child, record.dataDirectory == journal.dataIdentity,
              journal.dataIdentity == (try FolderIdentity(files.data)) else { throw unknown }
        try requireDatabasePeer(context.databaseSocket, process: child)
    } else {
        let port = service == .apache ? journal.ports.web : journal.ports.puma
        guard ack.scope == .full, redminePortOwned(port, service: service, files: files) else { throw unknown }
    }
}

private func stopRedmineChild(_ service: RedmineService, context: RedmineContext, explicitStop: Bool) throws {
    let files = context.files
    let name = service.rawValue
    let temporaryDB = service == .mariadb && !entryIsMissing(context.temporaryBackupDB)
    let deadline = ContinuousClock.now + .seconds(12)
    let evidence = try entryIsMissing(files.record(name)) ? nil : decode(ServiceRecord.self, from: files.record(name))
    let uncertain = LocalWebError(StoredMessage("redmine.process-ownership-unverified", name))
    let root = try FolderIdentity(files.root)
    if let evidence, evidence.process == nil || evidence.launchRoot.map({ $0 != root }) == true { throw uncertain }

    let child = try verifiedRedmineChildForStop(until: temporaryDB ? .now + .seconds(4) : deadline, reason: uncertain) {
        let receipt = try entryIsMissing(files.record(name)) ? nil : decode(ServiceRecord.self, from: files.record(name))
        guard receipt?.process == evidence?.process, receipt?.launchRoot == evidence?.launchRoot,
              receipt?.dataDirectory == evidence?.dataDirectory else { throw uncertain }
        let native = files.pid(name)
        if !entryIsMissing(native) {
            var info = stat()
            guard lstat(native.path, &info) == 0 else {
                if errno == ENOENT { return .settling }
                throw uncertain
            }
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG else { throw uncertain }
            guard let text = try? String(contentsOf: native, encoding: .utf8) else {
                if entryIsMissing(native) { return .settling }
                throw uncertain
            }
            if text.isEmpty && evidence?.process != nil { return .settling }
            guard let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  pid > 1, pid == evidence?.process?.pid else { throw uncertain }
        }
        guard let expected = evidence?.process else { return .exited }
        guard expected.pid > 1, expected.start > 0 else { throw uncertain }
        if let current = identity(expected.pid), current.start != expected.start { throw uncertain }
        var status = siginfo_t()
        let isChild = waitid(P_PID, id_t(expected.pid), &status, WEXITED | WNOHANG | WNOWAIT) == 0
        if isChild && status.si_pid == expected.pid || serviceProcessState(expected) == .stopped { return .exited }
        guard let live = identity(expected.pid) else {
            // Only a reaped child or an absent PID establishes exit. An unreadable
            // executable on a live generation does not authorize cleanup.
            if kill(expected.pid, 0) == -1 && errno == ESRCH { return .exited }
            return .settling
        }
        guard live.start == expected.start else { throw uncertain }
        if !temporaryDB && !isChild {
            guard explicitStop, let receipt, receipt.launchParent == evidence?.launchParent else { throw uncertain }
            try verifyRedmineOrphan(service, context: context, record: receipt, child: expected)
        }
        if live.executable != expected.executable {
            // The fork gate initially runs the supervisor image. Other images
            // on the same PID are not evidence for this launch.
            guard isChild, live.executable == identity(getpid())?.executable else { throw uncertain }
            return .settling
        }
        if service != .mariadb {
            guard canonical(files.record(name)) == files.record(name).standardizedFileURL,
                  evidence?.launchRoot == root else { throw uncertain }
        }
        let option: String
        let path: String
        switch service {
        case .apache: (option, path) = ("-f", files.apache.path)
        case .puma: (option, path) = ("--pidfile", native.path)
        case .mariadb: (option, path) = ("--defaults-file=", files.maria.path)
        }
        let matchesArguments = service == .mariadb
            ? lw_database_arguments_match(expected.pid, option + path) != 0
            : lw_configuration_arguments_match(expected.pid, option, path) != 0
        if !matchesArguments {
            if service == .puma {
                let journal = try RedmineContext.readLocalJournal(files)
                try journal.verifyLocalWorkspace(context)
                let lock = try String(contentsOf: context.app.appending(path: "Gemfile.lock"), encoding: .utf8)
                let versions = lock.components(separatedBy: .newlines).filter { matches($0, #"^    puma \([0-9]+(?:\.[0-9]+)+\)\z"#) }
                guard versions.count == 1 else { throw uncertain }
                let version = versions[0].dropFirst("    puma (".count).dropLast()
                let rackup = files.config.appending(path: "redmine.ru")
                let title = "puma \(version) (tcp://127.0.0.1:\(journal.ports.puma)) [\(rackup.path)]"
                if lw_master_title_matches(expected.pid, title) != 0 { return .owned(expected) }
            }
            if redmineArgumentsIdentifyOtherSite(pid: expected.pid, option: option, path: path) { throw uncertain }
            return .settling
        }
        if service != .puma {
            do { try requireServiceOrigin(name, files: files, process: expected) }
            catch {
                // Origin verification reads kernel state again. Retry only a
                // disappearing identity/argv. Static origin mismatches are final.
                if identity(expected.pid) == nil { return .settling }
                let stillMatches = service == .mariadb
                    ? lw_database_arguments_match(expected.pid, option + path) != 0
                    : lw_configuration_arguments_match(expected.pid, option, path) != 0
                if !stillMatches, !redmineArgumentsIdentifyOtherSite(pid: expected.pid, option: option, path: path) {
                    return .settling
                }
                throw error
            }
        }
        return .owned(expected)
    }
    if let child {
        if temporaryDB {
            try shutDownTemporaryRedmineDB(context, process: child)
        } else {
            if !signalOwned(child, SIGTERM), serviceProcessState(child) == .running {
                throw LocalWebError(StoredMessage("redmine.signal-failed", name, String(cString: strerror(errno))))
            }
            _ = signalOwned(child, SIGCONT)
        }
        func stopped() -> Bool {
            serviceProcessState(child) == .stopped
        }
        let exitDeadline = temporaryDB ? ContinuousClock.now + .seconds(12) : deadline
        var didStop = stopped()
        while !didStop, ContinuousClock.now < exitDeadline {
            Thread.sleep(forTimeInterval: 0.075)
            didStop = stopped()
        }
        if !didStop {
            throw LocalWebError(StoredMessage("redmine.child-shutdown-unverified", name))
        }
    }
    if service == .mariadb { try Endpoint.unix(context.databaseSocket.path).checkUnused() }
    try removeRedmineRecord(files.pid(name))
    try removeRedmineRecord(files.record(name))
}

private func shutDownTemporaryRedmineDB(_ context: RedmineContext, process: ProcessIdentity) throws {
    let journal = try RedmineContext.readLocalJournal(context.files)
    try journal.verifyLocalWorkspace(context)
    let database = RedmineDatabase(configuration: RedmineConfiguration(context: context, journal: journal))
    let socket = context.databaseSocket
    func ownedDirectory() throws -> Bool {
        let record = readRecord("mariadb", context.files)
        return try owned(record) == process && record?.dataDirectory == journal.dataIdentity &&
            journal.dataIdentity == FolderIdentity(context.files.data)
    }
    if serviceProcessState(process) == .stopped { return }
    guard try ownedDirectory(), try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
    func literal(_ value: String) -> String { "0x" + value.utf8.map { String(format: "%02x", $0) }.joined() }
    let schema = context.database
    let tokenProof = "SELECT (SELECT BINARY token FROM `\(schema)`._localweb_install)=\(literal(journal.token)) INTO @lws_owner"
    var ownership = tokenProof + ";"
    if journal.stage == .dataDirectory {
        // Installation can fail before the atomic ownership-table DDL. The journal
        // permits only an absent schema or our recorded, still-empty creation.
        let empty = """
            SELECT NOT EXISTS(SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='\(schema)')
              OR (\(journal.databaseCreationPending == true ? 1 : 0)
                  AND NOT EXISTS(SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA='\(schema)')
                  AND NOT EXISTS(SELECT 1 FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA='\(schema)')
                  AND NOT EXISTS(SELECT 1 FROM information_schema.EVENTS WHERE EVENT_SCHEMA='\(schema)')) INTO @lws_owner
            """
        ownership = """
            SET @lws_check=IF(EXISTS(SELECT 1 FROM information_schema.TABLES
              WHERE TABLE_SCHEMA='\(schema)' AND TABLE_NAME='_localweb_install'),\(literal(tokenProof)),\(literal(empty)));
            PREPARE lws_check FROM @lws_check; EXECUTE lws_check; DEALLOCATE PREPARE lws_check;
            """
    }
    let sql = """
        \(ownership)
        SELECT IF(BINARY TRIM(TRAILING '/' FROM @@datadir)=\(literal(context.files.data.path))
          AND BINARY @@socket=\(literal(socket.path)) AND BINARY @@pid_file=\(literal(context.files.pid("mariadb").path))
          AND @@skip_networking=1 AND @@transaction_isolation='READ-COMMITTED' AND @lws_owner=1,
          'verified','foreign');
        """
    try withDatabaseSocketPin(socket, process: process) { pin in
        let client = Process()
        let (executable, arguments) = database.query(socket: pin)
        client.executableURL = executable
        client.arguments = arguments
        client.environment = database.configuration.environment
        try requestVerifiedShutdown(client, ownershipQuery: sql, stillOwned: ownedDirectory)
    }
}

func startRedmineDB(_ config: RedmineConfiguration, termination: RedmineTermination, adminIntent: UUID? = nil,
                    beforeSpawn: () throws -> Void = {}) throws {
    let context = config.context
    let files = context.files
    try LocalStack(home: context.home).withDatabaseStartReservation(files.data) {
        guard let directory = config.journal.dataIdentity, try FolderIdentity(files.data) == directory,
              try hasRedmineMarker(files.data, journal: config.journal) else { throw CreationMismatch() }
        guard entryIsMissing(files.record("mariadb")), entryIsMissing(files.pid("mariadb")) else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        try LocalStack(home: context.home).requireUnusedDatabaseFiles(files, socket: context.databaseSocket)
        try termination.checkSave()
        try beforeSpawn()
        try writeRedminePrivate(Data(config.maria().utf8), to: files.maria)
        try termination.checkSave()
        try spawn("mariadb", executable: context.settings.maria.appending(path: "bin/mariadbd"),
                  arguments: ["--defaults-file=\(files.maria.path)"], layout: files,
                  environment: config.environment, dataDirectory: directory, databaseAdminIntent: adminIntent,
                  reapOnExit: true, launchParent: identity(getpid()))
        let database = RedmineDatabase(configuration: config)
        try waitForRedmineChild(.mariadb, files: files, termination: termination, seconds: 30) { database.connected() }
    }
}

private func prepareRedmineWeb(_ config: RedmineConfiguration) throws {
    let files = config.files
    try config.configureRailsSettings()
    try writeRedminePrivate(Data(config.apache().utf8), to: files.apache)
    try writeRedminePrivate(Data(config.rackupContents.utf8), to: config.rackup)
    let httpdCheck = command(config.context.settings.httpd, ["-t", "-f", files.apache.path])
    guard httpdCheck.ok else { throw LocalWebError(StoredMessage("redmine.httpd-configuration-invalid", httpdCheck.text)) }
}

private struct RedmineChildExited: MessageError {
    let message = StoredMessage("redmine.child-exited")
}

private func startScopedWeb(_ config: RedmineConfiguration, candidate: RedmineLANConfiguration,
                            process: ProcessIdentity, termination: RedmineTermination, children: RedmineWebChildren,
                            beforeStart: () throws -> Void = {}) throws -> RedmineLANConfiguration {
    let context = config.context
    let journal = config.journal
    let files = context.files
    let database = RedmineDatabase(configuration: config)
    try beforeStart()
    let effective = try candidate.validatedForWebStart(ownsSchema: { database.ownsSchema() },
        imported: { LocalStack(home: context.home).redmineImportedFromBackup(journal) },
        passwordIssue: { redmineAdminPasswordIssue(schema: context.database) { database.query($0) } })
    try beforeStart()
    let web = RedmineConfiguration(context: context, journal: journal, lanBinding: effective.binding)
    try context.writeScope(RedmineRuntimeLAN(supervisor: process, configuration: effective), to: context.activeLANFile)
    try prepareRedmineWeb(web)
    try startRedminePuma(web, termination: termination, children: children)
    try beforeStart()
    try writeRedminePrivate(Data(randomSecret().utf8), to: files.health)
    try termination.checkSave()
    children.generations[.apache] = try spawn("apache", executable: context.settings.httpd, arguments: ["-DFOREGROUND", "-f", files.apache.path],
              layout: files, environment: commandEnvironment, reapOnExit: true, launchParent: process)
    try waitForRedmineChild(.apache, files: files, termination: termination, seconds: 10) {
        redmineApacheHealthy(context, journal: journal, lan: effective.binding)
    }
    return effective
}

extension LocalStack {
    func initialRedmineScope(_ context: RedmineContext, mode: RedmineSupervisorMode,
                                     process: ProcessIdentity) throws -> (scope: RedmineScope, generation: UUID) {
        if mode == .direct {
            return try withLocalLock(at: context.scopeLock, deadline: .now + .seconds(6)) {
                guard let record = readRecord(mode.record, context.files), record.process == process,
                      record.launchRoot == (try FolderIdentity(context.files.root)), let generation = record.databaseAdminIntent,
                      let request = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest),
                      request.matches(context), request.isLive, request.generation == generation, request.previous == nil,
                      request.supervisor == nil, request.database == nil else {
                    throw LocalWebError(StoredMessage("redmine.scope-unsupported"))
                }
                try context.consumeScopeRequest(request)
                if request.scope == .full { try removeRedmineRecord(context.recoveredDBIntent) }
                return (request.scope, generation)
            }
        }
        if !entryIsMissing(context.recoveredDBIntent) { return (.db, UUID()) }
        if mode == .agent { return (try context.registeredAgentScope(), UUID()) }
        return (.full, UUID())
    }

    private func requireDatabaseScopeRequest(_ context: RedmineContext, generation: UUID) throws {
        guard let request = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted),
              request.matches(context), request.scope == .db, request.generation == generation,
              request.previous == nil else { throw LocalWebError(StoredMessage("redmine.scope-timeout")) }
    }

    private func verifyRedmineDatabaseBootstrap(_ context: RedmineContext, journal: RedmineJournal) throws {
        try context.requireRedmineRegistered()
        try requireNoRedmineRestore(context, forSupervisor: true)
        try requireNoRedmineImport(context.site.id)
        guard entryIsMissing(context.temporaryBackupDB),
              try !databaseOperationIsActive(context.backupLock),
              ["puma", "apache"].allSatisfy({ entryIsMissing(context.files.record($0)) && entryIsMissing(context.files.pid($0)) })
        else { throw LocalWebError(StoredMessage("dbAdmin.maintenance")) }
        let observed = observeDatabase(files: context.files, settings: context.settings, socket: context.databaseSocket,
            verifyStopped: {
                guard journal.dataIdentity == (try FolderIdentity(context.files.data)),
                      try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
            }, verifySQL: { _ in throw CreationMismatch() })
        guard observed.state == .stopped else { throw LocalWebError(observed.reason ?? coreText("dbAdmin.identity")) }
    }

    // Serialize a daemon's new acknowledgement with the saver's last generation
    // check + UUID write. A request already present belongs to the old Web
    // generation. Older supervisors still read exactly the same request file.
    func publishRedmineServiceGeneration(_ context: RedmineContext, mode: RedmineSupervisorMode,
                                         ack: RedmineScopeAcknowledgement) throws -> String? {
        guard mode == .daemon else { try context.publishScope(ack); return nil }
        return try withLocalLock(at: context.scopeLock) {
            let stale = try redmineBackupRequest(context)
            try context.publishScope(ack)
            return stale
        }
    }

    private func superviseScope(_ context: RedmineContext, mode: RedmineSupervisorMode, staleBackup: String?,
                                ack: inout RedmineScopeAcknowledgement, candidate: inout RedmineLANConfiguration?,
                                resolved: inout RedmineLANConfiguration?, termination: RedmineTermination, children: RedmineWebChildren) throws {
        var staleRequest = staleBackup
        var resumeRequest: String?
        let files = context.files
        var config = RedmineConfiguration(context: context, journal: try requireInstalledRedmine(context),
                                          lanBinding: resolved?.binding)
        while !termination.requested {
            guard owned(readRecord("mariadb", files)) == ack.database else { throw RedmineChildExited() }
            if mode != .daemon, !entryIsMissing(context.scopeRequest) {
                let request: RedmineScopeRequest?
                do {
                    request = try withLocalLock(at: context.scopeLock, deadline: .now + .milliseconds(150)) {
                        guard let request = try? context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest),
                              request.matches(context), request.follows(ack), request.isLive,
                              (try? redmineSupervisor(mode, context: context)) == ack.supervisor else { return nil }
                        try context.consumeScopeRequest(request)
                        if request.scope == .full { try removeRedmineRecord(context.recoveredDBIntent) }
                        return request
                    }
                } catch is LocalLockTimeout { continue }
                if let request {
                    try applyScopeRequest(request, context: context, mode: mode, ack: &ack, config: &config, candidate: &candidate,
                                          resolved: &resolved, termination: termination, children: children)
                }
            }
            if ack.scope == .db || ack.failure != nil {
                termination.wait(upTo: 0.15)
                continue
            }
            if resumeRequest == nil, let request = try redmineBackupRequest(context), request != staleRequest,
               owned(readRecord("puma", files)) != nil {
                try children.verify(.puma, context: context)
                guard try redmineBackupRequest(context) == request else { continue }
                try stopRedmineChild(.puma, context: context)
                try writeRedminePrivate(Data(request.utf8), to: context.backupReady)
                while !termination.requested, try redmineBackupRequest(context) == request {
                    guard owned(readRecord("mariadb", files)) != nil else { throw CreationMismatch() }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                if (try? String(contentsOf: context.backupReady, encoding: .utf8)) == request {
                    try removeRedmineRecord(context.backupReady)
                }
                if termination.requested { break }
                resumeRequest = request
            }
            guard RedmineService.allCases.allSatisfy({ (resumeRequest != nil && $0 == .puma) || owned(readRecord($0.rawValue, files)) != nil }) else {
                // A Web failure cannot authorize stopping the independently healthy DB.
                let fault = StoredMessage("redmine.child-exited")
                do {
                    if mode == .agent { try context.persistAgentScope(.db) }
                    try stopScopedWeb(context, children: children)
                    if mode == .daemon, let candidate {
                        let effective = try startScopedWeb(config, candidate: candidate, process: ack.supervisor, termination: termination, children: children)
                        resolved = effective
                        config = RedmineConfiguration(context: context, journal: config.journal, lanBinding: effective.binding)
                        ack = RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
                            scope: .full, supervisor: ack.supervisor, database: ack.database)
                    } else {
                        ack = RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
                            scope: .db, supervisor: ack.supervisor, database: ack.database)
                        try recordRedmineStartupFailure(LocalWebError(fault), context: context)
                    }
                } catch {
                    ack.webClosureUnverified = true
                    ack.failure = StoredMessage(error)
                    try recordRedmineStartupFailure(error, context: context)
                }
                staleRequest = try publishRedmineServiceGeneration(context, mode: mode, ack: ack)
                continue
            }
            if let request = resumeRequest, !termination.requested {
                do {
                    try children.verify(.puma, context: context)
                    try stopRedmineChild(.puma, context: context)
                    try startRedminePuma(config, termination: termination, children: children)
                    resumeRequest = nil
                } catch {
                    try writeRedminePrivate(Data(request.utf8), to: context.backupResumeFailure)
                }
            }
            // Wake immediately for shutdown instead of delaying child verification
            // until the next health poll.
            termination.wait(upTo: resumeRequest == nil ? 0.25 : 2)
        }
    }

    private func applyScopeRequest(_ request: RedmineScopeRequest, context: RedmineContext, mode: RedmineSupervisorMode,
                                   ack: inout RedmineScopeAcknowledgement, config: inout RedmineConfiguration,
                                   candidate: inout RedmineLANConfiguration?, resolved: inout RedmineLANConfiguration?,
                                   termination: RedmineTermination, children: RedmineWebChildren) throws {
        let files = context.files
        func requireRequest() throws {
            guard request.matches(context), request.follows(ack),
                  try redmineSupervisor(mode, context: context) == ack.supervisor,
                  owned(readRecord("mariadb", files)) == ack.database, !termination.requested else { throw CreationMismatch() }
        }
        var failure: StoredMessage?
        var webStopFailed = false
        try requireRequest()
        do {
            if request.scope == .db {
                if mode == .agent {
                    try context.persistAgentScope(.db)
                }
                try stopScopedWeb(context, children: children)
            } else {
                let journal = try requireInstalledRedmine(context)
                let requested = try preflightRedmineWeb(context, journal: journal)
                let effective = try startScopedWeb(RedmineConfiguration(context: context, journal: journal), candidate: requested,
                    process: ack.supervisor, termination: termination, children: children, beforeStart: requireRequest)
                candidate = requested
                resolved = effective
                config = RedmineConfiguration(context: context, journal: journal, lanBinding: effective.binding)
            }
        } catch {
            if request.scope == .full {
                do { try stopScopedWeb(context, children: children) }
                catch let cleanupError {
                    failure = .localized("redmine.startup-and-cleanup-failed", [StoredMessage(error), StoredMessage(cleanupError)])
                    webStopFailed = true
                }
                if !webStopFailed, (try? adminUsers("redmine:" + context.site.id).isEmpty) == true {
                    let rejected = RedmineScopeAcknowledgement(site: context.site.id, creationId: context.creationId,
                        generation: request.generation, scope: ack.scope, supervisor: ack.supervisor,
                        database: ack.database, failure: StoredMessage(error), stopping: true)
                    try context.publishScope(rejected)
                    throw error
                }
            }
            if request.scope == .db { webStopFailed = true }
            if failure == nil { failure = StoredMessage(error) }
        }
        // The accepted file cannot be cancelled. Publish the result before releasing the grant.
        try requireRequest()
        if failure == nil, request.scope == .full {
            if mode == .agent { try context.persistAgentScope(.full) }
            try removeRedmineRecord(context.startupFailureFile)
        }
        ack = RedmineScopeAcknowledgement(site: context.site.id, creationId: context.creationId,
            generation: request.generation, scope: failure == nil ? request.scope : ack.scope,
            supervisor: ack.supervisor, database: ack.database, failure: failure, webClosureUnverified: webStopFailed ? true : nil)
        try context.publishScope(ack)
        if try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted) == request {
            try removeRedmineRecord(context.scopeAccepted)
        }
    }

    func closeDatabaseAdminBeforeRedmineStart(_ context: RedmineContext) throws {
        try closeAdminWebBeforeDatabaseReplacement(context)
    }

    func stopScopedWeb(_ context: RedmineContext, children: RedmineWebChildren? = nil, stop: (RedmineService, RedmineContext) throws -> Void = stopRedmineChild) throws {
        var failures: [StoredMessage] = []
        for service in [RedmineService.apache, .puma] {
            do {
                try children?.verify(service, context: context)
                try stop(service, context)
            }
            catch { failures.append(StoredMessage(error)) }
        }
        if !failures.isEmpty {
            let closed = (try? verifyRedminePublicListenersClosed(context)) != nil
            failures.insert(StoredMessage(closed ? "redmine.partial-web-closed" : "redmine.partial-web-unknown"), at: 0)
            throw LocalWebError(.joined(failures, separator: " "))
        }
        try verifyClosedRedmineWeb(context)
        try removeRedmineRecord(context.files.health)
        // DB-only shutdown and subsequent stop requests still verify listener closure.
    }
}

func verifyClosedRedmineWeb(_ context: RedmineContext) throws {
    let journal = try RedmineContext.readLocalJournal(context.files)
    try journal.verifyLocalWorkspace(context)
    for name in ["puma", "apache"] {
        guard entryIsMissing(context.files.record(name)), entryIsMissing(context.files.pid(name)) else {
            throw LocalWebError(StoredMessage("redmine.child-shutdown-unverified", name))
        }
    }
    try Endpoint.tcp(journal.ports.puma).checkUnused()
    try verifyRedminePublicListenersClosed(context)
}

private func verifyRedminePublicListenersClosed(_ context: RedmineContext) throws {
    let journal = try RedmineContext.readLocalJournal(context.files)
    try journal.verifyLocalWorkspace(context)
    try Endpoint.tcp(journal.ports.web).checkUnused()
    let runtime = try readRedmineRuntimeLAN(at: context.activeLANFile)
    if let binding = runtime == nil ? journal.legacyLAN : runtime?.configuration.binding {
        try Endpoint.tcp(binding.port, address: binding.address).checkUnused(verifyingClosure: true)
    }
    if !entryIsMissing(context.files.apache) {
        try requireRedminePrivate(context.files.apache, mode: 0o600, type: S_IFREG)
        let configuration = try String(contentsOf: context.files.apache, encoding: .utf8)
        for line in configuration.components(separatedBy: .newlines) {
            let directive = line.trimmingCharacters(in: .whitespaces)
            guard directive.hasPrefix("Listen ") else { continue }
            let endpoint = directive.dropFirst("Listen ".count)
            guard let colon = endpoint.lastIndex(of: ":"), let port = UInt16(endpoint[endpoint.index(after: colon)...]),
                  port > 0 else { throw CreationMismatch() }
            let address = String(endpoint[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if address != "127.0.0.1" || port != journal.ports.web { try Endpoint.tcp(port, address: address).checkUnused(verifyingClosure: true) }
        }
    }
}

func startRedminePuma(_ config: RedmineConfiguration, termination: RedmineTermination, children: RedmineWebChildren? = nil) throws {
    let files = config.files
    let journal = config.journal
    var env = config.environment
    env["BUNDLE_FROZEN"] = "true"
    try termination.checkSave()
    let puma = try spawn("puma", executable: config.software.ruby,
              arguments: [config.software.bundle.path, "exec", "puma", "--bind", "tcp://127.0.0.1:\(journal.ports.puma)",
                          "--tag", config.rackup.path, "--pidfile", files.pid("puma").path, config.rackup.path],
              layout: files, environment: env, reapOnExit: true, launchParent: identity(getpid()))
    children?.generations[.puma] = puma
    try waitForRedmineChild(.puma, files: files, termination: termination, seconds: 42) {
        redminePortOwned(journal.ports.puma, service: .puma, files: files)
            && httpStatus(journal.ports.puma, path: "/login") == 200
    }
}

private func waitForRedmineChild(_ service: RedmineService, files: Layout, termination: RedmineTermination,
                                 seconds: Double, health: () -> Bool) throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    repeat {
        if termination.requested { throw LocalWebError(StoredMessage("redmine.startup-interrupted")) }
        if pidMatches(service, files: files), health() { return }
        if (try? redmineOwnedProcess(service.rawValue, files: files)) == nil {
            // Exec can briefly show the parent's executable while the spawn gate opens.
            if ContinuousClock.now + .seconds(seconds - 0.5) >= deadline { break }
        }
        Thread.sleep(forTimeInterval: 0.1)
    } while ContinuousClock.now < deadline
    throw LocalWebError(StoredMessage("redmine.child-not-ready", service.rawValue, files.logs.path))
}

private func pidMatches(_ service: RedmineService, files: Layout) -> Bool {
    guard let child = owned(readRecord(service.rawValue, files)),
          let text = try? String(contentsOf: files.pid(service.rawValue), encoding: .utf8) else { return false }
    return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) == child.pid
}

private func redminePortOwned(_ port: UInt16, service: RedmineService, files: Layout) -> Bool {
    guard let process = owned(readRecord(service.rawValue, files)) else { return false }
    return systemCommand("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(process.pid)", "-t",
                                          "-iTCP:\(port)", "-sTCP:LISTEN"], timeout: 1) == "\(process.pid)"
}

private func redmineApacheHealthy(_ context: RedmineContext, journal: RedmineJournal, lan: RedmineLAN?) -> Bool {
    let files = context.files
    // The file is only accessible through the loopback probe route and the private runtime directory.
    guard pidMatches(.apache, files: files),
          let nonce = try? String(contentsOf: files.health, encoding: .utf8),
          httpBody(journal.ports.web, path: "/__localweb_redmine_health") == nonce else { return false }
    return redminePortOwned(journal.ports.web, service: .apache, files: files)
        && (lan.map { redminePortOwned($0.port, service: .apache, files: files) } ?? true)
}

func redmineResponding(_ context: RedmineContext, journal: RedmineJournal, lan: RedmineLAN?) -> Bool {
    redmineApacheHealthy(context, journal: journal, lan: lan)
        && pidMatches(.puma, files: context.files) && pidMatches(.mariadb, files: context.files)
        && httpStatus(journal.ports.web, path: "/login") == 200
}

struct RedmineRuntimeLAN: Codable {
    let supervisor: ProcessIdentity
    let configuration: RedmineLANConfiguration
}

func readRedmineRuntimeLAN(at file: URL) throws -> RedmineRuntimeLAN? {
    try readRedminePrivateRecord(RedmineRuntimeLAN.self, at: file)
}

private func activeRedmineRuntime(_ context: RedmineContext) throws -> RedmineRuntimeLAN? {
    guard let runtime = try readRedmineRuntimeLAN(at: context.activeLANFile),
          identity(runtime.supervisor.pid) == runtime.supervisor else { return nil }
    return runtime
}

func readRedminePrivateRecord<T: Decodable>(_ type: T.Type, at file: URL) throws -> T? {
    if entryIsMissing(file) { return nil }
    do {
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        return try decode(T.self, from: file)
    } catch {
        if entryIsMissing(file) { return nil }
        throw error
    }
}

func retryRedminePreflight<Journal, Configuration>(
    mode: RedmineSupervisorMode, termination: RedmineTermination, wait: (TimeInterval) -> Void,
    load: () throws -> Journal, preflight: (Journal) throws -> Configuration,
    recordFailure: (Error) throws -> Void
) throws -> (Journal, Configuration)? {
    while !termination.requested {
        let journal = try load()
        if termination.requested { return nil }
        do {
            return (journal, try preflight(journal))
        } catch {
            guard mode != .direct else { throw error }
            if termination.requested { return nil }
            try recordFailure(error)
            wait(30)
        }
    }
    return nil
}

private func redmineStartupFailure(_ context: RedmineContext) throws -> StoredMessage? {
    try readRedminePrivateRecord(StoredMessage.self, at: context.startupFailureFile)
}

private func redmineStartupMessage(_ error: Error, resolved: RedmineLANConfiguration?) -> StoredMessage {
    let cause = StoredMessage(error)
    guard let binding = resolved?.binding else { return cause }
    let endpoint = [resolved?.interface, binding.url?.absoluteString].compactMap { $0 }.joined(separator: " ")
    return .localized("redmine.lan-start-failure", [.text(endpoint), cause])
}

private func recordRedmineStartupFailure(_ error: Error, context: RedmineContext,
                                        resolved: RedmineLANConfiguration? = nil) throws {
    let message = redmineStartupMessage(error, resolved: resolved)
    try writeRedminePrivate(JSONEncoder().encode(message), to: context.startupFailureFile)
}
