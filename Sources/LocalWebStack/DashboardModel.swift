import AppKit
import LocalWebCore
import OSLog
import SwiftUI

let quitLog = Logger(subsystem: "org.localredmineserver.app", category: "quit")

@MainActor
final class DashboardModel: ObservableObject {
    let stack: LocalStack
    private let environmentPreferences: LocalEnvironmentPreferences?
    let environmentOverride: Bool
    @Published private(set) var environmentWarning: String?
    @Published var environmentError: String?
    @Published private var pendingEnvironmentChoice: LocalEnvironment.Pending?
    var pendingEnvironment: URL? { pendingEnvironmentChoice?.folder }
    @Published private(set) var configuration: DashboardConfiguration?
    @Published private(set) var status: StackStatus?
    @Published private(set) var statusError: String?
    @Published private(set) var installations: [PHPInstallation] = []
    @Published private(set) var serviceVersions: [String: BinaryVersion] = [:]
    @Published private(set) var softwareReport: SoftwareCheck?
    @Published private(set) var databaseAdminSelection: DatabaseAdminTargetIdentity = .stack
    private var selectedDatabaseAdminName: String?
    @Published private var adminTargets: [DatabaseAdminRedmineTarget] = []
    @Published private var adminStatuses: [DatabaseAdminTargetIdentity: DatabaseAdminStatus] = [:]
    @Published private var adminMessages: [DatabaseAdminTargetIdentity: DatabaseAdminNotice] = [:]
    @Published private var adminObservationErrors: [DatabaseAdminTargetIdentity: String] = [:]
    @Published private var adminConnections: [DatabaseAdminTargetIdentity: DatabaseAdminConnection] = [:]
    @Published private(set) var adminSoftware: DatabaseAdminStatus?
    @Published private(set) var databaseAdminInstance: DatabaseAdminTargetIdentity?
    private var accountRecords: Set<DatabaseAdminTargetIdentity>?
    @Published private(set) var databaseAdminFocus: UUID?
    private var adminCheckedAt: [DatabaseAdminTargetIdentity: Date] = [:]
    @Published private var adminObservations: [DatabaseAdminTargetIdentity: DatabaseObservation] = [:]

    private struct DatabaseObservation {
        let state: ServiceState?
        let date: Date
        let redmineRunning: Bool?
        let scope: RedmineScope?
    }

    var databaseAdminTarget: String { databaseAdminSelection.id }
    var databaseAdminStatus: DatabaseAdminStatus? {
        guard databaseAdminSelectionReason == nil else { return nil }
        return adminStatuses[databaseAdminSelection]
    }
    private enum DatabaseAdminNotice {
        case message(String)
        case blocked(DatabaseAdminBlock)

        init(error: String, retry: String? = nil) {
            // Core exposes block errors as localized descriptions. Match only its complete
            // messages so an error with additional diagnostic detail is always preserved.
            if let block = DatabaseAdminBlock.allCases.first(where: { error == $0.reason || error == $0.reason + " " + $0.nextAction }) {
                self = .blocked(block)
            } else {
                self = .message([error, retry].compactMap { $0 }.joined(separator: " "))
            }
        }
    }

    var databaseAdminMessage: String? {
        switch adminMessages[databaseAdminSelection] {
        case .message(let text):
            if let reason = databaseAdminStatus?.permissions?.reason,
               text == reason || text == reason + " " + appText("databaseAdmin.setup-retry") { return nil }
            return text
        case .blocked(let block):
            guard databaseAdminStatus?.blocked != block else { return nil }
            let guidance = DatabaseAdminPresentation.guidance(block: block, hasPHP: databaseAdminStatus.map { !$0.phpOptions.isEmpty })
            return guidance.reason + " " + guidance.next
        case nil: return nil
        }
    }
    var databaseAdminConnection: DatabaseAdminConnection? {
        databaseAdminSelectionReason == nil ? adminConnections[databaseAdminSelection] : nil
    }
    var databaseAdminConfigured: Bool? {
        switch databaseAdminAccountState {
        case .verified: true
        case .unconfigured, .unavailable: false
        default: nil
        }
    }
    var databaseAdminAccountState: DatabaseAdminAccountState? {
        guard databaseAdminSelectionReason == nil else { return nil }
        if let state = databaseAdminConnection?.accountState { return state }
        if let status = databaseAdminStatus {
            return status.connection.accountState ?? (status.connection.configured && status.databaseRunning ? .verified : .unconfigured)
        }
        if accountRecords?.contains(databaseAdminSelection) == true { return .recorded }
        if adminObservationErrors[databaseAdminSelection] != nil || databaseAdminLastChecked != nil { return .unverified }
        return accountRecords == nil ? nil : .unconfigured
    }
    @Published private(set) var databaseAdminPHP: String?
    private var dashboardObservesDatabase = false
    private var automaticDatabaseCheck = false
    private var databaseObservationShowsChecking = false
    private var databaseObservationRetryPending = false
    private var databaseObservationOnActivation = false
    private var databaseObservationAfterOperation = false
    private var adminWebObservation: (target: DatabaseAdminTargetIdentity?, date: Date)?
    var databaseAdminInteractionLocked: Bool {
        busy || quitState != .idle || databaseAdminWorking || (databaseAdminChecking && !automaticDatabaseCheck)
    }
    var databaseAdminUnavailable: Bool {
        databaseAdminWorking || (databaseAdminChecking && databasePanelChecking) || quitState != .idle
    }

    var databaseAdminSites: [DatabaseAdminRedmineTarget] {
        adminTargets.filter { $0.unavailableReason == nil }
    }

    private var selectedDatabaseAdminSite: DatabaseAdminRedmineTarget? {
        adminTargets.first { $0.identity == databaseAdminSelection }
    }
    var databaseAdminSelectionReason: String? {
        guard databaseAdminSelection != .stack else {
            return stack.redmineOnly ? appText("redmine.choose-site") : nil
        }
        if let site = selectedDatabaseAdminSite { return site.unavailableReason }
        return appText(adminTargets.contains { $0.identity.id == databaseAdminTarget }
                       ? "databaseAdmin.recreated-target" : "databaseAdmin.missing-target")
    }
    func databaseAdminTargetName(_ target: DatabaseAdminTargetIdentity) -> String {
        if target == .stack { return appText("databaseAdmin.stack") }
        let name = adminTargets.first { $0.identity == target }?.name
            ?? (target == databaseAdminSelection ? selectedDatabaseAdminName : nil)
            ?? String(target.id.dropFirst("redmine:".count))
        return appText("databaseAdmin.redmine", name)
    }
    func selectDatabaseAdminTarget(_ target: DatabaseAdminTargetIdentity) {
        guard !databaseAdminInteractionLocked, target != databaseAdminSelection else { return }
        let site = databaseAdminSites.first { $0.identity == target }
        guard (!stack.redmineOnly && target == .stack) || site != nil else { return }
        cancelDatabaseObservation()
        selectedDatabaseAdminName = site?.name
        databaseAdminSelection = target
        databaseAdminFocus = nil
        requestDatabaseObservation()
    }

    func canFocusDatabaseAdmin(_ site: DashboardSite) -> Bool {
        guard !databaseAdminInteractionLocked, let creation = site.redmineCreationID else { return false }
        return databaseAdminSites.contains { $0.identity == .init(id: "redmine:" + site.id, creationID: creation) }
    }

    func focusDatabaseAdmin(_ site: DashboardSite) {
        guard canFocusDatabaseAdmin(site) else { return }
        selectDatabaseAdminTarget(.init(id: "redmine:" + site.id, creationID: site.redmineCreationID))
        databaseAdminFocus = UUID()
        if stack.redmineOnly { openDatabaseAdminSettings() }
    }

    var databaseAdminState: ServiceState? {
        guard databaseAdminSelectionReason == nil else { return nil }
        if let verified = databaseAdminStatus?.permissions?.state {
            switch verified {
            case .running: return .running
            case .stopped: return .stopped
            case .unverified: return .unresponsive
            }
        }
        return adminObservations[databaseAdminSelection]?.state
    }
    var databaseAdminLastChecked: Date? {
        guard databaseAdminSelectionReason == nil else { return nil }
        return adminCheckedAt[databaseAdminSelection]
    }
    var databasePanelChecking: Bool {
        guard databaseAdminSelectionReason == nil else { return false }
        return (databaseAdminChecking && databaseObservationShowsChecking)
            || (databaseAdminStatus == nil && databaseAdminLastChecked == nil)
    }

    var databaseVerificationLabel: String {
        if databasePanelChecking { return appText("dashboardView.checking") }
        switch databaseAdminStatus?.permissions?.state {
        case .running: return appText("databaseAdmin.verified-running")
        case .stopped: return appText("redmine.stopped")
        case .unverified, nil: return appText("redmine.state-unverified")
        }
    }

    private var databaseStatusNeeded: String {
        if let reason = databaseAdminSelectionReason { return reason }
        return appText(databasePanelChecking ? "dashboardView.checking" : "databaseAdmin.check-first")
    }

    var databaseAdminPasswordBlock: String? {
        if let permissions = databaseAdminStatus?.permissions { return permissions.connectionBlock }
        return databaseStatusNeeded
    }
    var databaseAdminOpenBlock: String? {
        if let status = databaseAdminStatus, status.permissions != nil { return status.phpMyAdminBlock }
        return databaseStatusNeeded
    }

    var databaseStartBlock: String? {
        guard let permission = databaseAdminStatus?.permissions else {
            return databaseStatusNeeded
        }
        return permission.startBlock
    }

    var databaseStopBlock: String? {
        guard let permission = databaseAdminStatus?.permissions else {
            return databaseStatusNeeded
        }
        return permission.stopBlock
    }

    var databaseCloseBlock: String? {
        guard let status = databaseAdminStatus else { return databaseStatusNeeded }
        return status.closePHPMyAdminBlock
    }

    func databaseActionExplanation(_ reason: String) -> String {
        if let guidance = databaseAdminGuidance, reason == guidance.reason, !guidance.next.isEmpty {
            return reason + " " + guidance.next
        }
        if reason == DatabaseAdminBlock.unset.reason {
            return reason + " " + appText("databaseAdmin.setup-guidance")
        }
        return reason
    }

    var databaseActionReasons: [String] {
        if databasePanelChecking { return [appText("dashboardView.checking")] }
        if databaseAdminWorking { return [appText("databaseAdmin.working")] }
        var explanations = databaseAdminStatus == nil ? [adminObservationErrors[databaseAdminSelection] ?? databaseAdminMessage].compactMap { $0 } : []
        for reason in [databaseStartBlock, databaseStopBlock, databaseAdminOpenBlock, databaseCloseBlock].compactMap({ $0 }) {
            let explanation = databaseActionExplanation(reason)
            if !explanations.contains(explanation) { explanations.append(explanation) }
        }
        return explanations
    }

    var unavailableDatabaseSites: [DashboardSite] {
        configuration?.sites.filter { $0.kind == .redmine && databaseUnavailableReason($0) != nil } ?? []
    }

    func databaseUnavailableReason(_ site: DashboardSite) -> String? {
        if let redmineRegistryError { return appText("redmine.unverified-reason", redmineRegistryError) }
        let target = adminTargets.first { $0.identity == .init(id: "redmine:" + site.id, creationID: site.redmineCreationID) }
        if target?.notInstalled == true { return appText("databaseAdmin.redmine-not-installed") }
        return target?.unavailableReason.map { appText("redmine.unverified-reason", $0) }
    }

    var databaseAdminPickerTargets: [DatabaseAdminTargetIdentity] {
        var targets = (stack.redmineOnly ? [] : [DatabaseAdminTargetIdentity.stack]) + databaseAdminSites.map(\.identity)
        if databaseAdminSelectionReason != nil && (!stack.redmineOnly || databaseAdminSelection != .stack) {
            targets.append(databaseAdminSelection)
        }
        return targets
    }
    @Published private(set) var databaseAdminWorking = false
    @Published private(set) var databaseAdminChecking = false
    private var databaseAdminAction: Task<Void, Never>?
    private var databaseAdminRefresh: Task<Void, Never>?
    private let readDatabaseObservation: @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus
    private let readDatabaseAdminStatus: @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus
    @Published private(set) var checkingSoftware = false
    private var helpWindow: NSWindow?

    func showHelp() {
        guard quitState == .idle else { return }
        if helpWindow == nil { helpWindow = DashboardHelp.makeWindow() }
        helpWindow?.makeKeyAndOrderFront(nil)
    }
    @Published var panel: Panel?
    @Published private(set) var saves: [String: RestoreProgress] = [:]
    @Published private(set) var quitWaitingFor: String?
    @Published private(set) var hyperVProgress: RestoreProgress?
    private var importCancellation: RedmineImportCancellation?
    @Published private(set) var cancellingSave = false
    @Published private var pausedSites: Set<UUID> = []
    private var activeCancellation: RedmineSaveCancellation?
    private var quitCancellation: RedmineSaveCancellation?
    @Published private var quitLockWait: RestoreDetail?

    var scheduledSaveSite: String? {
        guard backupMonitor.saving else { return nil }
        return saves.values.first { $0.operation == .save(.periodic) && $0.end == nil }?.site
    }

    func saveProgress(_ site: DashboardSite) -> RestoreProgress? {
        guard let progress = saves[site.id], progress.creationID == site.redmineCreationID else { return nil }
        return progress
    }

    func dismissSave(_ progress: RestoreProgress) {
        guard saves[progress.site]?.id == progress.id, progress.end != nil else { return }
        saves[progress.site] = nil
    }

    private func finishSave(_ id: String) {
        saves[id]?.succeed()
        guard let progress = saves[id], !progress.needsAttention else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, quitState == .idle else { return }
            dismissSave(progress)
        }
    }

    func cancelQuitSave() {
        guard quitState == .preparing || quitState == .saving || quitState == .waitingToStop, quitCancellation != nil else { return }
        cancellingSave = true
        if let importCancellation {
            importCancellation.cancel()
            return
        }
        activeCancellation?.cancel()
        quitCancellation?.cancel()
    }

    var canCancelQuitSave: Bool {
        quitCancellation != nil && quitState != .stopping && (quitState == .waitingToStop || quitState == .saving || quitWaitingFor != nil || quitLockWait != nil || importCancellation != nil)
    }

    @Published private(set) var verificationProgress: RestoreProgress?
    @Published private(set) var verificationResult: RedmineGenerationVerification?
    private var verificationCancellation: RedmineImportCancellation?
    @Published private(set) var restoreProgress: RestoreProgress?
    @Published var restore: GenerationSummary?
    var choosingSharedRoot = false
    @Published private(set) var operation: String?
    @Published private(set) var savingSite: String?
    @Published private(set) var failedSaves: Set<String> = []
    @Published private(set) var quitState = QuitState.idle
    @Published private var quitSaveName: String?
    @Published private(set) var redmineQuitSites: [RedmineQuitSite] = []
    @Published private(set) var redmineSchedule = RedmineBackupSchedule()
    @Published private(set) var redmineScheduleWarning: String?
    @Published private(set) var redmineBackupTimes: [String: RedmineBackupTimes] = [:]
    @Published private var periodicFailures: [UUID: RedmineRunHistory.PeriodicFailure] = [:]
    @Published private var backupMonitor = BackupMonitor()
    #if DEBUG
    private var screenshotStatus: RedmineStatus?

    func setOperationScreenshotState(_ progress: RestoreProgress, quit: Bool = false) {
        restoreProgress = progress.operation == .restore ? progress : nil
        saves = progress.operation == .restore ? [:] : [progress.site: progress]
        quitState = quit ? .saving : .idle
        quitCancellation = quit ? RedmineSaveCancellation() : nil
        redmineQuitSites = quit ? [.init(id: progress.site, name: "Sample Tracker", state: .saving)] : []
    }

    // The screenshot fixture has neither a live supervisor nor a periodic backup monitor.
    func setBackupScreenshotState(_ status: RedmineStatus, times: RedmineBackupTimes) {
        screenshotStatus = status
        backupMonitor = BackupMonitor(home: stack.home)
        redmineBackupTimes = [status.site: times]
    }
    #endif
    private var periodicSave: Task<Result<RedmineSaveResult?, Error>, Never>?

    private struct BackupMonitor: Equatable {
        var home: URL?
        var invalidSchedule = false
        var invalidStates: Set<UUID> = []
        var futureStates: Set<UUID> = []
        var grace: Set<String> = []
        var saving = false
        var lockBusy = false
    }

    func periodicFailure(_ site: DashboardSite) -> RedmineRunHistory.PeriodicFailure? {
        guard backupMonitor.home == stack.home, let creation = site.redmineCreationID else { return nil }
        return periodicFailures[creation]
    }

    func backupActivity(_ site: DashboardSite, status: RedmineStatus) -> RedmineBackupActivity {
        let id = site.redmineCreationID
        let monitor = backupMonitor.home == stack.home ? backupMonitor : BackupMonitor()
        let times = redmineBackupTimes[site.id].flatMap { $0.creationID == id && monitor.home != nil ? $0 : nil }
        let next = RedmineNextBackup.resolve(service: redmineServiceState(site),
            trial: site.redmineTrial != nil || status.trial != nil, enabled: redmineSchedule.enabled,
            invalidSchedule: monitor.invalidSchedule, invalidState: id.map(monitor.invalidStates.contains) == true,
            future: id.map(monitor.futureStates.contains) == true, grace: monitor.grace.contains(site.id),
            busy: busy || monitor.lockBusy || times?.deferred == true, retry: times?.retrying == true, next: times?.next)
        return RedmineBackupActivity(history: status.backupRuns, pendingCount: status.pendingGenerations.count,
                                     next: next, times: times)
    }

    struct RedmineBackupTimes: Equatable {
        let creationID: UUID
        let retrying: Bool
        let deferred: Bool
        let success: Date?
        let next: Date?
        let failureDate: Date?
        let failure: String?

        var retryNumber = 0
        var firstSince: Date?

        var retryLabel: String? {
            guard retrying, (1...3).contains(retryNumber), let next else { return nil }
            let parts = Calendar.current.dateComponents([.hour, .minute], from: next)
            return appText("progress.retry", String(retryNumber), String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0))
        }

        var hasCurrentFailure: Bool {
            failure != nil && (failureDate ?? .distantPast) > (success ?? .distantPast)
        }
    }
    private(set) var quitPreparationDrawn = false
    @Published private(set) var diagnostics: [String] = []
    @Published private(set) var serviceTransitions: [String: ServiceState] = [:]
    @Published var selected: String? {
        didSet {
            if selected != oldValue {
                branchRequest = nil
                restore = nil
            }
        }
    }
    @Published private var branchRequest: BranchDialog?
    @Published private var branchErrors: [String: String] = [:]
    @Published private var branchReceipts: [String: BranchReceipt] = [:]
    @Published var alertText: String?
    @Published var log: LogContent?
    @Published var message: String? { didSet { messageNeedsAttention = false } }
    @Published private(set) var messageNeedsAttention = false
    @Published private(set) var configurationRevision = UUID()
    @Published private var redmineRegistryError: String?
    private var redmineHistories: [DatabaseAdminTargetIdentity: RedmineSharedHistory] = [:]
    @Published var adoptionReview: LocalAdoptionPlan?
    @Published var resumeReview: ResumeDeletionPlan?
    @Published var archiveReview: LocalArchivePlan?
    @Published var deleteReview: DeleteReview?
    @Published var connectionInfo: ConnectionInfo?
    @Published var redmineDaemonExport: RedmineDaemonExport?
    @Published private(set) var redmineTrialProgress: RedmineTrial?
    @Published private(set) var redmineInstallations: [String: RedmineInstallationProgress] = [:]
    @Published private var redmineRuntimeStates: [String: RedmineServiceObservation] = [:]
    @Published private var redmineServiceFailures: [String: (action: RedmineControl, message: String)] = [:]
    @Published private var redmineTransition: (id: String, state: RedmineServicePresentation, mariaDB: RedmineServicePresentation, components: RedmineComponents?)?
    private var redmineRuntimeTask: Task<Void, Never>?
    private var redmineRuntimeRefreshRequested = false
    @Published private(set) var redmineLANVerified: Set<String> = []
    @Published private(set) var mampImportStage: MAMPSiteImportStage?
    @Published private(set) var mampImportResult: MAMPSiteImportResult?
    @Published private(set) var mampImportError: String?
    @Published var showsMAMPImportWarning = false
    @Published var requestedMode: StackMode?
    struct LaunchChoice: Codable {
        var redmine = false
        var mode: StackMode?
        var target: DatabaseAdminTargetIdentity?
        var name: String?
    }

    @Published private(set) var launchChoice = LaunchChoice()
    private var launchChoiceFile: URL { stack.home.appending(path: "dashboard-launch.json") }
    var launchMode: StackMode { requestedMode ?? status?.mode ?? .site }

    var launchSite: DashboardSite? {
        guard let target = launchChoice.target,
              databaseAdminSites.contains(where: { $0.identity == target }) else { return nil }
        return configuration?.sites.first { LaunchPresentation.redmineIdentity($0) == target }
    }

    var regularLaunchSite: DashboardSite? {
        guard !launchChoice.redmine, launchMode == .site,
              let site = selectedSite, site.kind != .redmine else { return nil }
        return site
    }

    var regularStartLabel: String {
        LaunchPresentation.regularStart(mode: launchMode, site: regularLaunchSite?.name,
            reapplying: regularLaunchSite?.published == true && apache?.state == .running)
    }

    func redmineLaunchAction(_ action: RedmineControl) -> LaunchPresentation.RedmineAction {
        let site = launchSite
        return .init(action: action, target: launchChoice.target, name: site?.name ?? launchChoice.name,
                     retrying: site.map(redmineServiceState) == .stopFailed,
                     enabled: launchChoice.redmine && site.map { canControlRedmine($0, action: action) } == true)
    }

    func selectLaunchMethod(_ mode: StackMode?) {
        launchChoice.redmine = mode == nil
        if let mode { requestedMode = mode }
        launchChoice.mode = requestedMode
        chooseOnlyLaunchTarget()
        saveLaunchChoice()
    }

    func selectLaunchTarget(_ identity: DatabaseAdminTargetIdentity) {
        guard let site = databaseAdminSites.first(where: { $0.identity == identity }) else { return }
        launchChoice.target = identity
        launchChoice.name = site.name
        saveLaunchChoice()
    }

    private func chooseOnlyLaunchTarget() {
        guard launchChoice.redmine, launchChoice.target == nil,
              databaseAdminSites.count == 1, let only = databaseAdminSites.first else { return }
        launchChoice.target = only.identity
        launchChoice.name = only.name
    }

    private func saveLaunchChoice() {
        do { try JSONEncoder().encode(launchChoice).write(to: launchChoiceFile, options: .atomic) }
        catch { alertText = error.localizedDescription }
    }

    func controlLaunchSite(_ action: RedmineControl, expectedTarget: DatabaseAdminTargetIdentity? = nil) {
        guard launchChoice.redmine, let target = launchChoice.target,
              expectedTarget == nil || target == expectedTarget,
              let site = launchSite, let creation = target.creationID,
              canControlRedmine(site, action: action) else { return }
        controlRedmine(site.id, action: action, expectedCreationID: creation)
    }

    var selectedRedmineStopSite: DashboardSite? {
        guard !launchChoice.redmine, launchMode == .site,
              let selectedSite, selectedSite.kind == .redmine else { return nil }
        return selectedSite
    }

    func stopSelectedRedmine(_ site: DashboardSite) {
        guard let selected = selectedRedmineStopSite, selected.id == site.id,
              selected.redmineCreationID == site.redmineCreationID else { return }
        controlRedmineSite(site, action: .stop)
    }

    func controlRedmineSite(_ site: DashboardSite, action: RedmineControl) {
        guard let creation = site.redmineCreationID,
              let current = configuration?.sites.first(where: { $0.id == site.id && $0.redmineCreationID == creation }),
              canControlRedmine(current, action: action) else { return }
        controlRedmine(site.id, action: action, expectedCreationID: creation)
    }

    @Published var requestedPHP: String?
    private var task: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var statusTimeoutTask: Task<Void, Never>?
    private var statusRefreshRequested = false
    private var sitesAwaitingStatus: Set<String> = []
    private let statusTimeout: Duration
    private let readStatus: (@Sendable (LocalStack) async throws -> StackStatus)?
    private let readRedmineRuntime: @Sendable (LocalStack, String) throws -> RedmineDashboardRuntime
    private let readRedmineMariaDB: @Sendable (LocalStack, String) async throws -> Bool
    private let runRedmineControl: (@Sendable (String, RedmineControl, UUID?) async throws -> Void)?

    enum Panel: String, Identifiable {
        case settings, databaseAdminSettings, diagnostics, createSite, importMAMP
        var id: Self { self }
    }

    struct BranchDialog: Identifiable {
        let id = UUID()
        let site: String
        let name: String
        let fingerprint: String
        let candidates: [GenerationSummary]
        let local: String?
        let startAfterAdoption: Bool
        var choice: GenerationSummary?
    }

    private struct BranchReceipt {
        let fingerprint: String
        let generation: String
        let backup: URL
    }

    struct DeleteReview: Identifiable {
        let keepFolder: SiteDeletionPlan
        let trashFolder: SiteDeletionPlan?
        var id: String { keepFolder.id }
    }

    struct ConnectionInfo: Identifiable {
        let id: String
        let connection: SiteDatabaseConnection?
    }

    struct LogContent: Identifiable {
        let id: String
        let text: String
    }

    init(stack: LocalStack, statusTimeout: Duration = .seconds(5),
         readStatus: (@Sendable (LocalStack) async throws -> StackStatus)? = nil,
         environmentPreferences: LocalEnvironmentPreferences? = nil, environment: LocalEnvironment? = nil,
         readRedmineRuntime: @escaping @Sendable (LocalStack, String) throws -> RedmineDashboardRuntime = {
             try $0.redmineRuntimeForDashboard(id: $1)
         },
         readRedmineMariaDB: @escaping @Sendable (LocalStack, String) async throws -> Bool = {
             try $0.redmineDedicatedMariaDBRunning(id: $1)
         },
         runRedmineControl: (@Sendable (String, RedmineControl, UUID?) async throws -> Void)? = nil,
         readDatabaseObservation: @escaping @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus = {
             try $0.observeDatabaseAdmin(target: $1.id, expectedIdentity: $1)
         },
         readDatabaseAdminStatus: @escaping @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminStatus = {
             try $0.databaseAdminStatus(target: $1.id, expectedIdentity: $1)
         }) {
        self.stack = stack
        let displayPreferences = try? stack.databaseAdminDisplayPreferences()
        accountRecords = displayPreferences?.identities
        databaseAdminPHP = displayPreferences?.php
        self.statusTimeout = statusTimeout
        self.readStatus = readStatus
        self.readRedmineRuntime = readRedmineRuntime
        self.readRedmineMariaDB = readRedmineMariaDB
        self.runRedmineControl = runRedmineControl
        self.readDatabaseObservation = readDatabaseObservation
        self.readDatabaseAdminStatus = readDatabaseAdminStatus
        self.environmentPreferences = environmentPreferences
        environmentOverride = environment?.usesEnvironmentVariable ?? false
        environmentWarning = environment?.warning
        pendingEnvironmentChoice = environment?.pendingChoice
        if !stack.redmineOnly && FileManager.default.fileExists(atPath: launchChoiceFile.path) {
            do {
                launchChoice = try JSONDecoder().decode(LaunchChoice.self, from: Data(contentsOf: launchChoiceFile))
                requestedMode = launchChoice.mode
            } catch { alertText = error.localizedDescription }
        }
    }

    var busy: Bool { operation != nil || quitState != .idle || backupMonitor.saving }
    var apache: ServiceStatus? { status?.services.first { $0.service == "apache" } }
    var availablePHP: [PHPInstallation] { installations.filter { $0.fpm != nil } }

    var serviceGroups: DashboardServiceGroups {
        let sites = configuration?.sites ?? []
        let redmine = sites.filter { $0.kind == .redmine }.map { site in
            DashboardServiceGroups.RedmineSite(site: site, state: redmineServiceState(site),
                components: redmineComponents(site), error: redmineServiceError(site),
                canRestore: hasRedmineBackup(site))
        }
        var phpVersions: [String: String] = [:]
        for installation in availablePHP {
            phpVersions[installation.series] = installation.version
        }
        for site in sites where site.kind != .redmine {
            if let series = site.php, let version = siteStatus(site)?.version, version.hasPrefix(series + ".") {
                phpVersions[series] = version
            }
        }
        return DashboardServiceGroups(statuses: status?.services ?? [], transitions: serviceTransitions,
            statusFailed: statusError != nil, versions: serviceVersions, phpVersions: phpVersions,
            expectedPHP: sites.compactMap(\.php) + availablePHP.map(\.series), redmine: redmine)
    }

    func canRestore(_ generation: GenerationSummary, in info: SiteGenerations) -> Bool {
        !busy && !info.pending && !generation.pruned
    }

    func openSettings() { openSettings(panel: .settings) }

    func openDatabaseAdminSettings() { openSettings(panel: .databaseAdminSettings) }

    private func openSettings(panel destination: Panel) {
        guard !busy, panel == nil, !choosingSharedRoot, restore == nil, alertText == nil,
              adoptionReview == nil, resumeReview == nil, archiveReview == nil, deleteReview == nil,
              connectionInfo == nil, log == nil, redmineDaemonExport == nil, branchRequest == nil else { return }
        retention = nil
        panel = destination
    }

    func monitor() async {
        dashboardObservesDatabase = true
        databaseObservationOnActivation = true
        if stack.redmineOnly { reloadSites() } else { reloadPHP() }
        var nextCheck = ContinuousClock.now + .seconds(10)
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return }
            if !stack.redmineOnly && (busy || !serviceTransitions.isEmpty) {
                let transitions = await Task.detached { [stack] in stack.serviceTransitions() }.value
                if transitions != serviceTransitions { serviceTransitions = transitions }
            }
            if ContinuousClock.now >= nextCheck {
                if configuration != nil { checkStatus() }
                nextCheck = ContinuousClock.now + .seconds(10)
            }
        }
    }

    func configureRedmineSchedule(_ schedule: RedmineBackupSchedule) {
        let previous = redmineSchedule
        update(appText("redmine.periodic-title")) { stack, model in
            model.redmineSchedule = try await Self.background(stack) {
                try $0.updateRedmineBackupSchedule { current in
                    if previous.keep != schedule.keep { current.keep = schedule.keep }
                    if previous.enabled != schedule.enabled { current.enabled = schedule.enabled }
                    if previous.calendar != schedule.calendar || previous.intervalSeconds != schedule.intervalSeconds {
                        current.calendar = schedule.calendar
                        current.intervalSeconds = schedule.intervalSeconds
                    }
                }
            }
        }
    }

    func configureRedmineBackupKeep(_ keep: Int, site: String, creationID: UUID) {
        update(appText("redmine.site-keep")) { stack, _ in
            try await Self.background(stack) {
                try $0.setRedmineBackupKeep(keep, id: site, expectedCreationID: creationID)
            }
        }
    }

    struct CalendarDelay {
        // A new revision, slot or persisted attempt supersedes any in-memory delay.
        private var tickets: [UUID: RedmineCalendarTicket] = [:]
        private var until: [UUID: (deadline: TimeInterval, retry: Bool)] = [:]

        mutating func observe(_ snapshot: RedminePeriodicSnapshot, elapsed: TimeInterval) {
            if snapshot.lockBusy {
                for id in tickets.keys { deferSave(id, at: elapsed) }
                return
            }
            var current: [UUID: RedmineCalendarTicket] = [:]
            for (site, runtime) in snapshot.sites {
                current[runtime.status.siteCreationID] = snapshot.decisions[site]?.ticket
            }
            until = until.filter { current[$0.key] == tickets[$0.key] && $0.value.deadline > elapsed }
            tickets = current
        }

        mutating func deferSave(_ id: UUID, at elapsed: TimeInterval, for duration: TimeInterval = 10, retry: Bool = false) {
            let deadline = elapsed + duration
            if tickets[id] != nil, deadline > (until[id]?.deadline ?? 0) { until[id] = (deadline, retry) }
        }

        mutating func record(_ result: Result<RedmineSaveResult?, Error>, for id: UUID, at elapsed: TimeInterval) {
            switch result {
            case .failure: deferSave(id, at: elapsed, for: 300, retry: true)
            case .success(nil): deferSave(id, at: elapsed)
            case .success(.some): break
            }
        }

        func retryDelay(_ id: UUID, at elapsed: TimeInterval) -> TimeInterval? {
            guard let delay = until[id], delay.retry, delay.deadline > elapsed else { return nil }
            return delay.deadline - elapsed
        }

        func deferred(_ id: UUID, at elapsed: TimeInterval) -> Bool { elapsed < (until[id]?.deadline ?? 0) }

        func due(_ id: UUID, at elapsed: TimeInterval) -> Bool {
            tickets[id] != nil && !deferred(id, at: elapsed)
        }
    }

    // Independent of the stack lock and the scheduler, including saves made by the CLI.
    func monitorSavePauses() async {
        guard stack.redmineOnly else { return }
        while !Task.isCancelled {
            let sites = configuration?.sites ?? []
            let paused = await Task.detached(priority: .utility) { [stack] in
                Set(sites.compactMap { site -> UUID? in
                    guard let creation = site.redmineCreationID,
                          stack.redmineBackupPaused(id: site.id, creationID: creation) else { return nil }
                    return creation
                })
            }.value
            if pausedSites != paused { pausedSites = paused }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func monitorRedmineBackups(clock: RedmineScheduleClock = .init()) async {
        guard stack.redmineOnly else { return }
        let started = clock.elapsed()
        var delay = CalendarDelay()
        var startup = RedmineBackupStartupGrace()
        var cleaned = Set<UUID>()
        var home = stack.home
        var deadlines: [UUID: RedmineBackupDeadline] = [:]
        var preflightFailures: [UUID: (Date, String)] = [:]
        while !Task.isCancelled {
            if quitState == .idle {
                let stack = self.stack
                if home != stack.home {
                    home = stack.home
                    deadlines.removeAll()
                    delay = CalendarDelay()
                    startup = RedmineBackupStartupGrace()
                    cleaned.removeAll()
                    preflightFailures.removeAll()
                    redmineBackupTimes = [:]
                    periodicFailures = [:]
                    saves = [:]
                    pausedSites = []
                    backupMonitor = BackupMonitor()
                }
                let ids = configuration?.sites.filter { $0.kind == .redmine }.map(\.id) ?? []
                for site in configuration?.sites ?? [] where site.kind == .redmine && site.redmineTrial == nil {
                    guard let creation = site.redmineCreationID, !cleaned.contains(creation) else { continue }
                    let id = site.id
                    let done = await Task.detached(priority: .utility) {
                        stack.cleanupRedmineWork(id: id, creationID: creation)
                    }.value
                    if done { cleaned.insert(creation) }
                }
                let (snapshot, failures) = await Task.detached(priority: .utility) {
                    (Result { try stack.redminePeriodicSnapshot(clock: clock, started: started) },
                     stack.redminePeriodicFailures(ids))
                }.value
                if quitState == .idle, self.stack.home == home {
                    if let failures, periodicFailures != failures { periodicFailures = failures }
                    switch snapshot {
                    case .success(let snapshot):
                        delay.observe(snapshot, elapsed: clock.elapsed())
                        if snapshot.lockBusy {
                            backupMonitor.lockBusy = true
                            break
                        }
                        let schedule = snapshot.schedule
                        let waiting = startup.observe(snapshot.sites, clock: clock)
                        let sites = snapshot.sites.mapValues(\.status)
                        let calendar = schedule.calendar != nil
                        let warning = snapshot.warnings.sorted { $0.key < $1.key }
                            .map { $0.key + " — " + $0.value }.joined(separator: "\n")
                        let notice = warning.isEmpty ? nil : warning
                        if redmineScheduleWarning != notice { redmineScheduleWarning = notice }
                        let monitor = BackupMonitor(home: home, invalidStates: snapshot.invalidStates,
                            futureStates: snapshot.futureStates, grace: Set(waiting.keys))
                        if backupMonitor != monitor { backupMonitor = monitor }
                        if redmineSchedule != schedule { redmineSchedule = schedule }
                        deadlines = deadlines.filter { key, _ in sites.values.contains { $0.siteCreationID == key } }
                        let times = sites.map { site, status in
                            let id = status.siteCreationID
                            let elapsed = clock.elapsed()
                            let retryDelay = calendar ? delay.retryDelay(id, at: elapsed) : nil
                            let next: Date?
                            if calendar {
                                next = retryDelay.map { clock.now() + $0 } ?? snapshot.decisions[site]?.next
                            } else {
                                if let timing = snapshot.sites[site]?.timing {
                                    deadlines[id, default: .init()].observe(timing)
                                }
                                next = deadlines[id]?.next(schedule, started: started).map { clock.now() + ($0 - elapsed) }
                            }
                            let fallback = preflightFailures[id]
                            let useFallback = (fallback?.0 ?? .distantPast) > max(status.lastSuccessAt ?? .distantPast,
                                                                                  status.lastFailureAt ?? .distantPast)
                            let retrying = calendar
                                ? retryDelay != nil || snapshot.decisions[site]?.retrying == true
                                : (deadlines[id]?.retry ?? 0) > 0 && (next ?? .distantPast) > clock.now()
                            // Backoff controls scheduling only. Show a wait only for a currently held lease.
                            let deferred = snapshot.waitingForLock(id)
                            let retryNumber = calendar ? snapshot.decisions[site]?.retryNumber ?? 0 : deadlines[id]?.retry ?? 0
                            return (site, RedmineBackupTimes(creationID: id, retrying: retrying, deferred: deferred,
                                success: status.lastSuccessAt, next: next.map { max($0, waiting[site] ?? .distantPast) },
                                failureDate: useFallback ? fallback?.0 : status.lastFailureAt,
                                failure: useFallback ? fallback?.1 : status.lastFailureReason, retryNumber: retryNumber,
                                firstSince: snapshot.sites[site]?.timing?.firstSince))
                        }
                        let bySite = Dictionary(uniqueKeysWithValues: times)
                        if redmineBackupTimes != bySite { redmineBackupTimes = bySite }
                        let elapsed = clock.elapsed()
                        let due = bySite.filter { site, time in
                            guard waiting[site] == nil, snapshot.sites[site]?.timing != nil else { return false }
                            guard calendar else {
                                return (deadlines[time.creationID]?.next(schedule, started: started) ?? .infinity) <= elapsed
                            }
                            return delay.due(time.creationID, at: elapsed)
                        }.min { ($0.value.next ?? .distantFuture, $0.key) < ($1.value.next ?? .distantFuture, $1.key) }
                        if busy, calendar, let due { delay.deferSave(due.value.creationID, at: elapsed) }
                        if !Task.isCancelled, !busy, let id = due?.key, let runtime = snapshot.sites[id] {
                            let status = runtime.status
                            let creation = status.siteCreationID
                            let retry = deadlines[creation]?.retry ?? 0
                            let result = await runScheduledSave(id, creation: creation) { token, reporter in
                                try stack.saveRedminePeriodically(id: id, creationID: creation, lastSuccess: status.lastSuccessAt,
                                    fullGeneration: runtime.fullGeneration, ticket: snapshot.decisions[id]?.ticket,
                                    timing: runtime.timing, retry: retry, clock: clock, started: started, cancellation: token, reporter: reporter)
                            }
                            let now = clock.now()
                            if calendar { delay.record(result, for: creation, at: clock.elapsed()) }
                            switch result {
                            case .success(nil):
                                if !calendar { deadlines[creation, default: .init()].deferUntil(clock.elapsed() + 10) }
                            case .success(let save?):
                                preflightFailures[creation] = nil
                                if !calendar, save.publicationError != nil { deadlines[creation, default: .init()].recordFailure(at: clock.elapsed()) }
                            case .failure(let error):
                                if !calendar { deadlines[creation, default: .init()].recordFailure(at: clock.elapsed()) }
                                preflightFailures[creation] = (now, stack.redacted(error.localizedDescription))
                            }
                            if !busy, self.stack.home == home {
                                await refreshConfiguration()
                                checkStatus()
                            }
                        }
                    case .failure(let error):
                        backupMonitor = BackupMonitor(home: home, invalidSchedule: true)
                        redmineScheduleWarning = stack.redacted(error.localizedDescription)
                        redmineBackupTimes = [:]
                        quitLog.error("Cannot read periodic backup schedule: \(error.localizedDescription, privacy: .private)")
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
        }
    }

    func reloadSites() {
        update(appText("redmine.reloading-sites")) { _, _ in }
    }

    func reloadPHP() {
        update(appText("dashboardModel.detecting-php-again")) { stack, model in
            async let installations = Task.detached { stack.discoverPHP() }.value
            async let versions = Task.detached { stack.serviceVersions() }.value
            (model.installations, model.serviceVersions) = await (installations, versions)
        }
    }

    func useThisMac() {
        update(appText("dashboardModel.setting-data-folder")) { stack, model in
            try await Self.background(stack) { try $0.initializeForThisMac() }
            model.serviceVersions = await Task.detached { stack.serviceVersions() }.value
        }
    }

    func setSharedRoot(_ url: URL) {
        update(appText("dashboardModel.setting-data-folder")) { stack, model in
            try await Self.background(stack) { try $0.initialize(sharedRoot: url) }
            model.serviceVersions = await Task.detached { stack.serviceVersions() }.value
        }
    }

    func scheduleEnvironment(_ folder: URL) {
        guard let environmentPreferences, !environmentOverride else { return }
        update(appText("environment.saving"), environmentSwitch: true) { stack, model in
            model.pendingEnvironmentChoice = try await Self.background(stack) {
                try environmentPreferences.schedule(folder, from: $0.home)
            }
            model.environmentWarning = nil
            model.environmentError = nil
        }
    }

    func cancelEnvironmentSwitch() {
        guard let environmentPreferences, let pendingEnvironmentChoice, !environmentOverride else { return }
        update(appText("environment.cancelling"), environmentSwitch: true) { stack, model in
            let result = try await Self.background(stack) {
                try environmentPreferences.cancel(pendingEnvironmentChoice, from: $0.home)
            }
            model.environmentWarning = nil
            switch result {
            case .cancelled:
                model.pendingEnvironmentChoice = nil
                model.environmentError = nil
            case .changed(let pending):
                model.pendingEnvironmentChoice = pending
                model.environmentError = appText("environment.pending-changed")
            }
        }
    }

    @Published private(set) var retention: RetentionOverview?

    func refreshRetention() {
        changeRetention { _ in }
    }

    func setRetention(site: String, shared: String, backups: String) {
        guard let shared = Int(shared), let backups = Int(backups) else {
            alertText = appText("retention.range")
            return
        }
        changeRetention { try $0.setRetentionLimits(site: site, shared: shared, backups: backups) }
    }

    func confirmPruning(_ enabled: Bool) {
        changeRetention { try $0.confirmSharedPruning(enabled) }
    }

    func prune(_ reviewed: RetentionUsage) {
        let sharedAllowed = retention?.confirmation != nil
        changeRetention { try $0.prune(site: reviewed.id, reviewed: reviewed, sharedAllowed: sharedAllowed) }
    }

    private func changeRetention(_ action: @escaping @Sendable (LocalStack) throws -> Void) {
        update(appText("retention.title")) { stack, model in
            model.retention = try await Self.background(stack) {
                try action($0)
                return try $0.retentionOverview()
            }
        }
    }

    func setPorts(site: UInt16, health: UInt16) {
        execute(appText("dashboardModel.setting-ports")) { try $0.setPorts(site: site, health: health) }
    }

    func createSite(id: String, name: String?, path: String?, kind: SiteKind, php: String?,
                    database: Bool, existingFolder: Bool, wordpress: WordPressSetup?) {
        update(appText("dashboardModel.creating-site"), selectOnSuccess: { _ in id }) { stack, model in
            try await Self.background(stack) {
                try $0.createSite(id: id, path: path, kind: kind, php: php, database: database,
                                  name: name, existingFolder: existingFolder, wordpress: wordpress)
            }
            model.message = appText("dashboardModel.created-site", String(describing: id))
        }
    }

    func resetMAMPImport() {
        mampImportStage = nil
        mampImportResult = nil
        mampImportError = nil
        showsMAMPImportWarning = false
    }

    func importMAMPSite(folder: URL, id: String, name: String?, php: String?,
                        perform: (@Sendable (LocalStack, (MAMPSiteImportStage) -> Void) throws -> MAMPSiteImportResult)? = nil) {
        guard !busy else { return }
        resetMAMPImport()
        mampImportStage = .preflight
        update(MAMPSiteImportStage.preflight.label,
               selectOnSuccess: { $0.mampImportResult == nil ? nil : id }) { stack, model in
            let (stages, continuation) = AsyncStream.makeStream(of: MAMPSiteImportStage.self)
            let worker = Task.detached {
                defer { continuation.finish() }
                if let perform { return try perform(stack) { continuation.yield($0) } }
                return try stack.importMAMPSite(folder: folder, id: id, name: name, php: php) {
                    continuation.yield($0)
                }
            }
            for await stage in stages {
                model.mampImportStage = stage
                model.operation = stage.label
            }
            do {
                model.mampImportResult = try await worker.value
            } catch {
                let failure = MAMPImportFailure.wrapping(error, at: model.mampImportStage ?? .preflight)
                model.mampImportError = await model.safeError(failure)
                model.showsMAMPImportWarning = true
            }
            model.mampImportStage = nil
        }
    }

    func reviewDeletion(_ id: String) {
        update(appText("dashboardModel.reviewing-deletion-plan")) { stack, model in
            model.deleteReview = try await Self.background(stack) {
                let keep = try $0.siteDeletionPlan(id: id)
                return DeleteReview(keepFolder: keep, trashFolder: keep.selectingFolderForTrash())
            }
        }
    }

    func deleteSite(_ review: DeleteReview, trashFolder: Bool) {
        guard !busy else { return }
        let plan = trashFolder ? review.trashFolder : review.keepFolder
        guard let plan, plan.blocked == nil else { return }
        deleteReview = nil
        update(appText("dashboardModel.deleting-site")) { stack, model in
            let notice = try await Self.background(stack) {
                try $0.deleteSite(id: plan.id, deleteFolder: trashFolder, confirmedPlan: plan)
            }
            model.failedSaves.remove(plan.id)
            model.message = appText("dashboardModel.deleted-site", String(describing: plan.id)) + (notice.map { appText("dashboard.deletion.notice", String(describing: $0)) } ?? "")
        }
    }

    func reviewArchive(_ id: String) {
        update(appText("dashboardModel.reviewing-data-archive")) { stack, model in
            model.archiveReview = try await Self.background(stack) { try $0.localArchivePlan(id: id) }
        }
    }

    func archive(_ plan: LocalArchivePlan) {
        archiveReview = nil
        update(appText("dashboardModel.archiving-local-data")) { stack, model in
            let backup = try await Self.background(stack) { try $0.archiveLocalData(id: plan.id, confirmedPlan: plan) }
            model.message = appText("dashboardModel.archive-location", String(describing: backup.path))
        }
    }

    func reviewAdoption(_ id: String) {
        update(appText("dashboardModel.reviewing-data-adopt")) { stack, model in
            model.adoptionReview = try await Self.background(stack) { try $0.localAdoptionPlan(id: id) }
        }
    }

    func adopt(_ plan: LocalAdoptionPlan) {
        adoptionReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.adopting-local-data")) { try $0.adoptLocalData(id: plan.id, planToken: token) }
    }

    func resumeRestore(_ id: String) {
        execute(appText("dashboardModel.resuming-interrupted-restore")) { try $0.resumeRestore(id: id) }
    }

    func reviewResume(_ id: String) {
        update(appText("dashboardModel.checking-deletion-record")) { stack, model in
            model.resumeReview = try await Self.background(stack) { try $0.resumeDeletionPlan(id: id) }
        }
    }

    func resumeDeletion(_ plan: ResumeDeletionPlan) {
        resumeReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.finishing-interrupted-deletion")) { try $0.resumeDeletion(id: plan.id, planToken: token) }
    }

    func discardDeletionRecord(_ plan: ResumeDeletionPlan) {
        resumeReview = nil
        guard let token = plan.token else { return }
        execute(appText("dashboardModel.discarding-deletion-record")) { try $0.discardDeletionRecord(id: plan.id, planToken: token) }
    }

    func showConnection(_ id: String) {
        update(appText("dashboardModel.loading-connection-details")) { stack, model in
            let connection = try await Self.background(stack) { try $0.siteDatabaseConnection(id: id) }
            model.connectionInfo = ConnectionInfo(id: id, connection: connection)
        }
    }

    func start(_ id: String) {
        let site = configuration?.sites.first { $0.id == id }
        if let site, needsBranchAdoption(site) {
            openBranchDialog(id, startAfterAdoption: true)
            return
        }
        if let info = site?.generations,
           info.canStartFromLatest, let local = info.local, let latest = info.latest {
            startFromLatest(id, local: local, latest: latest, reviewedHistory: info.fingerprint)
            return
        }
        update(appText("dashboardModel.starting-site"), observeDatabaseAfter: true) { stack, model in
            try await Self.background(stack) { try $0.start(site: id) }
            model.requestedMode = .site
            model.branchErrors[id] = nil
        }
    }

    func startHtdocs(php: String?) {
        update(appText("dashboardModel.starting-htdocs"), observeDatabaseAfter: true) { stack, model in
            model.message = try await Self.background(stack) { try $0.startHtdocs(php: php) }
            model.requestedMode = php == nil ? .apache : .apachePHP
            model.requestedPHP = php
        }
    }

    func stop() {
        update(appText("dashboardModel.stopping-and-saving"), observeDatabaseAfter: true) { stack, model in
            model.message = nil
            let failedSites = model.failedSaves
            let report = try await Self.background(stack) { try $0.stopAndSave(retrying: failedSites) }
            model.message = report.text
            model.messageNeedsAttention = report.requiresAttention
            model.failedSaves.removeAll()
        }
    }

    func changePHP(_ id: String, to series: String) {
        execute(appText("dashboardModel.switching-php")) { try $0.setPHP(site: id, series: series) }
    }

    func save(_ id: String) {
        update(appText("dashboardModel.stopping-saving-site")) { _, model in
            try await model.saveSite(id, keepingServices: false)
        }
    }

    func saveSnapshot(_ id: String) {
        update(appText("dashboardModel.saving-database")) { _, model in
            try await model.saveSite(id, keepingServices: true)
        }
    }

    private func saveSite(_ id: String, keepingServices: Bool) async throws {
        savingSite = id
        message = nil
        defer { savingSite = nil }
        do {
            let report = try await Self.background(stack) { try $0.saveForDashboard(site: id, keepingServices: keepingServices) }
            message = report.text ?? appText("dashboardModel.there-are-no-new-local-changes-save")
            messageNeedsAttention = report.requiresAttention
            failedSaves.remove(id)
        } catch {
            failedSaves.insert(id)
            throw error
        }
    }

    func restore(_ id: String, generation: String) {
        update(appText("dashboardModel.verifying-restoring-generation")) { stack, model in
            try await Self.background(stack) { try $0.restore(site: id, generation: generation) }
            model.failedSaves.remove(id)
        }
    }

    func startFromLatest(_ id: String, local: String, latest: GenerationSummary, reviewedHistory: String?) {
        update(appText("dashboardModel.verifying-restoring-generation"), observeDatabaseAfter: true) { stack, model in
            model.message = nil
            let backup = try await Self.background(stack) { try $0.startFromLatest(site: id, local: local, latest: latest.id, reviewedHistory: reviewedHistory) }
            model.requestedMode = .site
            model.failedSaves.remove(id)
            model.message = appText("dashboardModel.latest-recovery-completed", latest.id, AppLocalization.date(latest.createdAt), latest.host, backup.path)
        }
    }

    var selectedSite: DashboardSite? { configuration?.sites.first { $0.id == selected } }

    func selectSite(_ id: String?) {
        if selected != id { selected = id }
        followSelectedSiteForLaunch()
        if let id { openBranchDialog(id) }
    }

    private func followSelectedSiteForLaunch() {
        guard let site = selectedSite else { return }
        if site.kind == .redmine {
            let target = launchTarget(for: site)
            launchChoice = .init(redmine: true, mode: requestedMode, target: target?.identity, name: target?.name)
            saveLaunchChoice()
        } else {
            selectLaunchMethod(.site)
        }
    }

    private func launchTarget(for site: DashboardSite) -> DatabaseAdminRedmineTarget? {
        guard let identity = LaunchPresentation.redmineIdentity(site) else { return nil }
        return databaseAdminSites.first { $0.identity == identity }
    }

    private func needsBranchAdoption(_ site: DashboardSite) -> Bool {
        site.generations?.branched == true && site.generations?.adoptedBranch == nil
    }

    private func canChooseBranch(_ site: DashboardSite) -> Bool {
        guard needsBranchAdoption(site), let info = site.generations else { return false }
        return info.issues.isEmpty && !info.pending && info.fingerprint != nil &&
            configuration?.interruptedRestores.contains(site.id) != true &&
            configuration?.interruptedDeletions.contains(site.id) != true &&
            configuration?.recoveryProblems.isEmpty == true
    }

    var selectedBranchReason: String? {
        guard let site = selectedSite, needsBranchAdoption(site) else { return nil }
        return site.generations?.blocked
    }

    var selectedCanChooseBranch: Bool {
        selectedSite.map(canChooseBranch) == true
    }

    var selectedAdoptedBranch: GenerationSummary? { selectedSite?.generations?.adoptedBranch }

    var selectedBranchError: String? { selected.flatMap { branchErrors[$0] } }

    var selectedBranchBackup: URL? {
        guard let site = selectedSite, let receipt = branchReceipts[site.id],
              site.generations?.fingerprint == receipt.fingerprint,
              selectedAdoptedBranch?.id == receipt.generation else { return nil }
        return receipt.backup
    }

    var branchDialog: BranchDialog? {
        guard let request = branchRequest, let site = selectedSite, site.id == request.site,
              canChooseBranch(site), site.generations?.fingerprint == request.fingerprint else { return nil }
        return request
    }

    func openBranchDialog(_ id: String, startAfterAdoption: Bool = false) {
        guard !busy, branchRequest == nil, panel == nil, !choosingSharedRoot,
              restore == nil, alertText == nil, adoptionReview == nil, resumeReview == nil,
              archiveReview == nil, deleteReview == nil, connectionInfo == nil, log == nil,
              let site = selectedSite, site.id == id, canChooseBranch(site),
              let info = site.generations, let fingerprint = info.fingerprint else { return }
        branchErrors[id] = nil
        branchRequest = BranchDialog(site: id, name: site.name, fingerprint: fingerprint,
                                     candidates: info.entries.filter { info.heads.contains($0.id) && !$0.pruned },
                                     local: info.local, startAfterAdoption: startAfterAdoption)
    }

    func closeBranchDialog(_ dialog: UUID) {
        if branchRequest?.id == dialog { branchRequest = nil }
    }

    func chooseBranchCandidate(_ generation: String, in dialog: UUID) {
        guard !busy, let request = branchDialog, request.id == dialog, request.choice == nil,
              let head = request.candidates.first(where: { $0.id == generation }) else { return }
        branchRequest?.choice = head
    }

    func adoptBranch(_ dialog: UUID) {
        guard !busy, let request = branchDialog, request.id == dialog, let head = request.choice else { return }
        branchRequest = nil
        branchErrors[request.site] = nil
        branchReceipts[request.site] = nil
        update(appText("dashboardModel.verifying-restoring-generation"), observeDatabaseAfter: request.startAfterAdoption) { stack, model in
            do {
                let backup = try await Self.background(stack) {
                    try $0.restoreReviewedBranchForDashboard(site: request.site, generation: head.id,
                                                             fingerprint: request.fingerprint)
                }
                model.failedSaves.remove(request.site)
                // Runtime status may still carry the publication error that the restore cleared.
                model.sitesAwaitingStatus.insert(request.site)
                guard await model.refreshConfiguration(),
                      let site = model.configuration?.sites.first(where: { $0.id == request.site }),
                      site.generations?.adoptedBranch?.id == head.id,
                      site.generations?.fingerprint == request.fingerprint else {
                    model.branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
                    return
                }
                model.branchReceipts[request.site] = BranchReceipt(fingerprint: request.fingerprint,
                                                                   generation: head.id, backup: backup)
                guard request.startAfterAdoption else { return }
                guard model.startIsAllowed(site) else {
                    model.branchErrors[request.site] = appText("dashboardView.branch-start-unavailable")
                    return
                }
                try await Self.background(stack) {
                    try $0.startReviewedBranchForDashboard(site: request.site, generation: head.id,
                                                           fingerprint: request.fingerprint)
                }
                model.requestedMode = .site
            } catch {
                model.branchErrors[request.site] = await model.safeError(error)
            }
        }
    }

    func recheckGenerations() {
        let site = selected
        update(appText("dashboardView.recheck-generations")) { _, model in
            if let site { model.branchErrors[site] = nil }
        }
    }

    func readDiagnostics() {
        update(appText("dashboardModel.running-diagnostics")) { stack, model in
            model.diagnostics = await Task.detached { stack.diagnosticReport() }.value
        }
    }

    func checkSoftware(htdocsPHP: String?) {
        guard !checkingSoftware else { return }
        checkingSoftware = true
        let sites = configuration?.sites ?? []
        let php = installations
        Task {
            let result = await Task.detached { [stack] in stack.checkSoftware(sites: sites, htdocsPHP: htdocsPHP, php: php) }.value
            softwareReport = result.report
            serviceVersions = result.services
            checkingSoftware = false
        }
    }

    func isPublished(_ site: DashboardSite) -> Bool {
        site.published && (apache?.alive ?? true)
    }

    func showLog(_ service: String) {
        update(appText("dashboardModel.loading-logs")) { stack, model in
            let text = try await Self.background(stack) { try $0.logs(service) }
            model.log = LogContent(id: service, text: text)
        }
    }

    func siteStatus(_ site: DashboardSite) -> SiteStatus? {
        guard !sitesAwaitingStatus.contains(site.id) else { return nil }
        return status?.sites.first { $0.id == site.id }
    }

    func canStart(_ site: DashboardSite) -> Bool {
        site.kind != .redmine && !busy && (canChooseBranch(site) || startIsAllowed(site))
    }

    private func startIsAllowed(_ site: DashboardSite) -> Bool {
        siteStatus(site)?.requiresReview != true &&
            (site.generations?.blocked == nil || site.generations?.canStartFromLatest == true) &&
            site.generations?.pending != true && configuration?.interruptedRestores.contains(site.id) != true &&
            configuration?.interruptedDeletions.contains(site.id) != true &&
            (site.php.map { series in availablePHP.contains { $0.series == series } } ?? true)
    }

    func siteError(_ site: DashboardSite) -> String? {
        siteStatus(site)?.error ?? site.saveFailure ?? site.lastError
    }

    func generationLabels(_ site: DashboardSite) -> [String] {
        let info = site.generations
        return SitePresentation.generationLabels(
            usesDatabase: site.usesDatabase, saving: savingSite == site.id || (quitState == .saving && info?.unsaved == true),
            failed: failedSaves.contains(site.id) || site.saveFailure != nil,
            unsaved: info?.unsaved == true || isPublished(site), saved: info?.local != nil, pending: info?.pending == true,
            newer: info?.newer == true, branched: needsBranchAdoption(site), hasIssues: info?.issues.isEmpty == false,
            adoptedBranch: info?.adoptedBranch != nil
        )
    }

    var quitProgressLabel: String? {
        if let quitLockWait { return appText("restore.detail." + quitLockWait.rawValue) }
        if quitState == .preparing, let hyperVProgress {
            return appText(hyperVProgress.operation == .hyperV(checkOnly: true) ? "progress.inspect.running" : "progress.import.running")
        }
        if stack.redmineOnly {
            if quitState == .stopping { return appText("redmine.quit-finalizing") }
            if quitState == .preparing || quitState == .saving { return appText("redmine.quit-saving") }
        }
        if quitState == .saving, let quitSaveName {
            return appText("dashboardModel.saving-site-before-quit", quitSaveName)
        }
        return quitState.progressLabel
    }

    func requestQuit(completion: @escaping (Bool) -> Void, showSaveReport: @escaping (String) -> Void = { _ in },
                     displayProgress: @escaping () -> Void = {},
                     waitForPreparationFrame: @escaping () async -> Void = {},
                     choose: @escaping (String) -> QuitChoice) {
        guard quitState.request() else { return }
        let requestedAt = Date()
        // Move an import into the inline panel so the sheet cannot obscure quit preparation.
        if restoreProgress?.importing == true || hyperVProgress != nil, panel == .createSite { panel = nil }
        redmineQuitSites = []
        quitPreparationDrawn = false
        quitLog.info("DB save preparation state published")
        branchRequest = nil
        invalidateStatusCheck()
        redmineRuntimeTask?.cancel()
        databaseAdminRefresh?.cancel()
        databaseAdminRefresh = nil
        databaseAdminChecking = false
        automaticDatabaseCheck = false
        databaseObservationRetryPending = false
        databaseObservationAfterOperation = false
        databaseObservationOnActivation = false
        verificationCancellation?.cancel()
        let pending = task
        let periodic = periodicSave
        if stack.redmineOnly {
            quitCancellation = RedmineSaveCancellation()
            cancellingSave = false
            quitWaitingFor = saves.values.first { $0.end == nil }?.site
        }
        let admin = databaseAdminAction
        stack.beginDatabaseAdminTermination()
        Task {
            displayProgress()
            await admin?.value
            await waitForPreparationFrame()
            if let periodic {
                quitLog.notice("Waiting for the periodic Redmine save")
                _ = await periodic.value
                quitLog.notice("Periodic Redmine save completed")
            }
            if let pending {
                quitLog.notice("Waiting for the dashboard operation")
                await pending.value
                quitLog.notice("Dashboard operation completed")
            }
            quitWaitingFor = nil
            var skipSave: QuitAlternative?
            var retrying = failedSaves
            while true {
                let save = skipSave == nil
                do {
                    if save, quitCancellation?.requested == true { throw CancellationError() }
                    let report = try await performShutdown(save: save, retrying: retrying, requestedAt: requestedAt, display: displayProgress)
                    quitSaveName = nil
                    if !stack.redmineOnly, let text = report.text {
                        quitState.showingSaveReport()
                        showSaveReport(restoreDisplayText(text))
                    }
                    quitState.finish()
                    completion(true)
                    return
                } catch {
                    if let failure = error as? ShutdownSaveFailure { retrying = failure.attemptedSites }
                    quitSaveName = nil
                    let stopping = quitState == .stopping || !save
                    let cancelled = quitCancellation?.requested == true
                    quitState.fail()
                    // Do not reacquire an operation lock while presenting a quit failure.
                    if !stack.redmineOnly { await refreshConfiguration() }
                    quitAlternative = stack.redmineOnly ? alternative(stopping: stopping, cancelled: cancelled) : .discard
                    let reason: String
                    if cancelled {
                        let message = Localization.text(RedmineBackupCause.cancelled.rawValue, arguments: [])
                        let failures = redmineQuitSites.filter(\.failed).map { $0.detail(saves[$0.id]) }
                        reason = ([message] + failures).joined(separator: "\n\n")
                    } else if !stack.redmineOnly {
                        reason = await safeError(error)
                    } else {
                        var details = redmineQuitSites.map { $0.detail(saves[$0.id]) }
                        if stopping || !redmineQuitSites.contains(where: \.failed) {
                            let guidance = appText(stopping ? "redmine.quit-stop-failed" : "redmine.quit-next")
                            details.insert(await safeError(error) + "\n" + guidance, at: 0)
                        }
                        reason = details.joined(separator: "\n\n")
                    }
                    let choice = !save && cancelled ? QuitChoice.cancel : choose(restoreDisplayText(reason))
                    let alternative = quitAlternative
                    quitAlternative = nil
                    switch choice == .discard && alternative == nil ? .cancel : choice {
                    case .retry:
                        // Web may have changed while the stop failure was displayed.
                        if skipSave != .discard {
                            skipSave = nil
                            quitState.retry()
                            if stack.redmineOnly { quitCancellation = RedmineSaveCancellation() }
                            cancellingSave = false
                            redmineQuitSites = []
                            displayProgress()
                        } else {
                            quitCancellation = stack.redmineOnly ? RedmineSaveCancellation() : nil
                            quitState.discard()
                        }
                    case .discard:
                        quitState.confirmDiscard()
                        quitCancellation = stack.redmineOnly ? RedmineSaveCancellation() : nil
                        cancellingSave = false
                        redmineQuitSites = []
                        skipSave = alternative
                        quitState.discard()
                    case .cancel:
                        stack.cancelDatabaseAdminTermination()
                        quitState.cancel()
                        quitCancellation = nil
                        cancellingSave = false
                        saves = saves.filter { $0.value.needsAttention }
                        redmineQuitSites = []
                        if configuration != nil { checkStatus() }
                        completion(false)
                        return
                    }
                }
            }
        }
    }

    func recordQuitPreparationFrame() {
        guard quitState == .preparing, !quitPreparationDrawn else { return }
        quitPreparationDrawn = true
        quitLog.info("DB save preparation frame drawn")
    }

    private func performShutdown(save: Bool, retrying: Set<String>, requestedAt: Date, display: () -> Void) async throws -> DatabaseSaveReport {
        if stack.redmineOnly {
            return try await performRedmineShutdown(save: save, requestedAt: requestedAt, display: display)
        }
        let (events, continuation) = AsyncStream<(LocalStack.ShutdownProgress, DispatchSemaphore)>.makeStream()
        let worker = Task.detached(priority: .userInitiated) { [stack] in
            defer { continuation.finish() }
            return try stack.shutDown(saveChanges: save, retrying: retrying) { phase in
                let rendered = DispatchSemaphore(value: 0)
                continuation.yield((phase, rendered))
                rendered.wait()
            }
        }
        for await (phase, rendered) in events {
            await showQuitProgress(phase, display: display)
            rendered.signal()
        }
        return try await worker.value
    }

    private enum QuitEvent: Sendable {
        case waiting(RestoreDetail)
        case phase(LocalStack.ShutdownProgress)
        case step(String, RestoreEvent)
    }

    private func performRedmineShutdown(save: Bool, requestedAt: Date, display: () -> Void) async throws -> DatabaseSaveReport {
        let (events, updates) = AsyncStream<QuitEvent>.makeStream()
        let cancellation = quitCancellation
        let worker = Task.detached(priority: .userInitiated) { [stack] in
            defer { updates.finish() }
            let reporter = RedmineShutdownReporter(quitRequestedAt: requestedAt, waiting: { updates.yield(.waiting($0)) }) { site in
                RedmineRestoreReporter(id: UUID()) { updates.yield(.step(site, $0)) }
            }
            return try stack.shutDown(saveChanges: save, cancellation: cancellation, reporter: reporter) {
                updates.yield(.phase($0))
            }
        }
        for await event in events {
            switch event {
            case .waiting(let detail):
                quitLockWait = detail
            case .step(let id, let value):
                if saves[id]?.id != value.operationID {
                    let creation = configuration?.sites.first { $0.id == id }?.redmineCreationID
                    saves[id] = .init(site: id, importing: false, id: value.operationID, start: value.time,
                                      operation: .save(.quit), creationID: creation)
                }
                saves[id]?.receive(value)
            case .phase(let phase):
                quitLockWait = nil
                if case .stopping = phase { quitCancellation = nil; cancellingSave = false }
                await showQuitProgress(phase, display: display)
                if case .redmine(let id, _, let state) = phase {
                    switch state {
                    case .skippedStopped, .skippedTrial, .skippedDatabaseOnly, .skippedUnmanaged: saves[id] = nil
                    case .completed: saves[id]?.succeed()
                    case .failed(let reason, let result):
                        if result?.published == true { saves[id]?.succeed() }
                        else { saves[id]?.recordFailure(redacted: result?.publicationError ?? reason) }
                    default: break
                    }
                }
            }
        }
        quitLockWait = nil
        return try await worker.value
    }

    private func showQuitProgress(_ phase: LocalStack.ShutdownProgress, display: () -> Void) async {
        if case .redmine(let id, let name, let state) = phase {
            if quitState != .stopping { quitState.show(phase) }
            let row = RedmineQuitSite(id: id, name: name, state: state)
            if let index = redmineQuitSites.firstIndex(where: { $0.id == id }) { redmineQuitSites[index] = row }
            else { redmineQuitSites.append(row) }
            return
        }
        let previous = quitProgressLabel
        quitState.show(phase)
        if case .saving(let name) = phase { quitSaveName = name }
        else { quitSaveName = nil }
        if quitProgressLabel != previous {
            // Allow SwiftUI to commit the updated footer before the worker continues.
            try? await Task.sleep(for: .milliseconds(50))
            display()
        }
    }

    enum QuitAlternative { case discard, quitAnyway }
    private(set) var quitAlternative: QuitAlternative?

    var quitLogs: [(name: String, url: URL)] {
        let root = stack.home.appending(path: "redmine")
        let logs = redmineQuitSites.compactMap { row -> (String, URL)? in
            guard row.id.range(of: #"^[a-z][a-z0-9_-]{0,31}\z"#, options: .regularExpression) != nil else { return nil }
            let folder = root.appending(path: row.id).appending(path: "logs")
            let file = folder.appending(path: "operations.log")
            guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
            return (row.name, FileManager.default.fileExists(atPath: file.path) ? file : folder)
        }
        return logs.isEmpty ? [(appText("progress.openLog"), stack.home.appending(path: "logs"))] : logs
    }

    private func alternative(stopping: Bool, cancelled: Bool) -> QuitAlternative? {
        guard !stopping else { return nil }
        var recoveryFailed = false, unsaved = false
        for row in redmineQuitSites {
            guard case .failed(_, let result) = row.state else { continue }
            let progress = saves[row.id]
            if result?.cleanupCause != nil || progress?.run?.cleanupCause != nil {
                guard let result, result.workspaceCleanupOnly, result.published,
                      result.publicationError == nil, result.recovery == .confirmed else { return nil }
                continue
            }
            if let result, result.published, result.publicationError == nil, result.recovery == .failed {
                recoveryFailed = true
            } else {
                // Identity and scope checks can fail before a run is recorded.
                guard result?.recovery == .confirmed || progress?.run?.recovery == .confirmed ||
                      (result == nil && progress?.timings[.pauseRedmine] == nil &&
                       (progress?.run == nil || progress?.run?.recovery == .notNeeded)) else { return nil }
                unsaved = true
            }
        }
        if recoveryFailed && (unsaved || cancelled) { return nil }
        // A registry or lock failure can precede the first site report.
        return unsaved || cancelled || !redmineQuitSites.contains(where: \.failed) ? .discard : .quitAnyway
    }

    struct RedmineQuitSite: Identifiable {
        let id: String
        let name: String
        let state: RedmineQuitSaveState

        var failed: Bool {
            if case .failed = state { return true }
            return false
        }

        func detail(_ progress: RestoreProgress?) -> String {
            var lines = [name, summary]
            if case .failed(_, let result) = state {
                let step: RestoreStep = result?.cleanupCause != nil ? .cleanUp :
                    result?.recovery == .failed ? .resumeRedmine :
                    result?.published == false ? .publishSave : progress?.current ?? .saveCheck
                lines.append(appText("restore.step." + step.rawValue))
                lines.append(appText("progress.recovery") + " — " + (progress?.recoveryLabel ?? appText("redmine.state-unverified")))
                let next = result?.recovery == .failed ? appText("progress.restart") :
                    progress?.run == nil ? appText("redmine.quit-next") : progress?.nextAction ?? appText("redmine.quit-next")
                lines.append(appText("progress.next") + " — " + next)
            }
            return lines.joined(separator: "\n")
        }

        var summary: String {
            switch state {
            case .checking: appText("redmine.quit-checking")
            case .waiting: appText("redmine.quit-waiting")
            case .saving: appText("redmine.quit-saving-site")
            case .publishing: appText("redmine.quit-publishing")
            case .skippedDatabaseOnly: appText("redmine.quit-skipped-db")
            case .skippedTrial: appText("redmine.quit-skipped-trial")
            case .skippedUnmanaged: appText("redmine.quit-skipped-unmanaged")
            case .skippedStopped: appText("redmine.quit-skipped-stopped")
            case .completed(let result): Self.details(result).joined(separator: "\n")
            case .failed(let reason, let result):
                ((result.map { Self.details($0) } ?? []) + [appText("progress.cause") + " — " + reason]).joined(separator: "\n")
            }
        }

        static func details(_ result: RedmineSaveResult) -> [String] {
            let generation = result.generation
            let publication = appText(result.published ? "redmine.quit-published" : "redmine.quit-publication-failed")
            var lines = [appText(result.reused ? "redmine.quit-reused" : "redmine.quit-created",
                                 AppLocalization.date(generation.createdAt), String(generation.id.uuidString.prefix(8))), publication]
            if let running = result.databaseRunning {
                lines.append(appText(running ? "redmine.quit-db-running" : "redmine.quit-db-stopped"))
            }
            return lines
        }
    }

    enum QuitChoice { case retry, discard, cancel }

    private func execute(_ label: String, _ action: @escaping @Sendable (LocalStack) throws -> Void) {
        update(label) { stack, _ in try await Self.background(stack, action) }
    }

    private func update(_ label: String, environmentSwitch: Bool = false, observeDatabaseAfter: Bool = false,
                        selectOnSuccess: ((DashboardModel) -> String?)? = nil,
                        _ action: @escaping (LocalStack, DashboardModel) async throws -> Void) {
        guard !busy else { return }
        if environmentSwitch { environmentError = nil }
        if observeDatabaseAfter || !databaseObservationRetryPending { cancelDatabaseObservation() }
        invalidateStatusCheck()
        redmineRuntimeTask?.cancel()
        operation = label
        task = Task {
            var siteToSelect: String?
            do {
                try await action(stack, self)
                siteToSelect = selectOnSuccess?(self)
            }
            catch {
                let message = await safeError(error)
                if environmentSwitch { environmentError = message }
                else {
                    alertText = message
                    self.message = message
                    messageNeedsAttention = true
                }
            }
            if !cancellingSave { await refreshConfiguration(selecting: siteToSelect) }
            operation = nil
            task = nil
            if observeDatabaseAfter && dashboardObservesDatabase { databaseObservationAfterOperation = true }
            resumeRequestedDatabaseObservation()
            if configuration != nil { checkStatus(retryDatabaseObservation: false) }
        }
    }

    @discardableResult
    private func refreshConfiguration(selecting id: String? = nil) async -> Bool {
        do {
            let hadConfiguration = configuration != nil
            let (dashboard, targets, histories) = try await Self.background(stack) { stack in
                let dashboard = try stack.dashboard()
                let targets = dashboard?.dataFolder.hasRegistry == true ? try stack.databaseAdminRedmineTargets() : []
                let histories = targets.compactMap { target -> (DatabaseAdminTargetIdentity, RedmineSharedHistory)? in
                    guard let creation = target.identity.creationID else { return nil }
                    let id = String(target.identity.id.dropFirst("redmine:".count))
                    return (target.identity, stack.redmineSharedHistory(id: id, creationID: creation))
                }
                return (dashboard, targets, Dictionary(uniqueKeysWithValues: histories))
            }
            redmineHistories = histories
            redmineRegistryError = nil
            configuration = dashboard
            setDatabaseAdminTargets(targets, fillLaunchTarget: id == nil)
            configurationRevision = UUID()
            if configuration == nil {
                status = nil
                statusError = nil
            }
            if let request = branchRequest, branchDialog == nil {
                branchRequest = nil
                branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
            }
            if let id, dashboard?.sites.contains(where: { $0.id == id }) == true {
                selected = id
                followSelectedSiteForLaunch()
            } else if (!hadConfiguration || selected != nil), configuration?.sites.contains(where: { $0.id == selected }) != true {
                selected = configuration?.sites.first?.id
            }
            return true
        } catch {
            if let request = branchRequest {
                branchRequest = nil
                branchErrors[request.site] = appText("dashboardView.branch-recheck-required")
            }
            let reason = await safeError(error)
            if stack.redmineOnly { configuration = nil; selected = nil }
            redmineRegistryError = appText("redmine.registry-reload-failed", reason)
            setDatabaseAdminTargets([])
            message = reason
            messageNeedsAttention = true
            configurationRevision = UUID()
            statusError = appText("dashboardModel.cannot-load-dashboard-settings")
            return false
        }
    }

    func checkStatus(retryDatabaseObservation: Bool = true) {
        // dashboard() scans DB generations under the operation lock. Poll only runtime status.
        guard !busy else { return }
        if retryDatabaseObservation && databaseObservationRetryPending { requestDatabaseObservation(showChecking: true) }
        refreshRedmineRuntime()
        guard !stack.redmineOnly else { return }
        if let statusTask {
            if statusTask.isCancelled { statusRefreshRequested = true }
            return
        }
        statusTask = Task.detached { [weak self, stack, readStatus, installations] in
            do {
                let result: StackStatus
                if let readStatus { result = try await readStatus(stack) }
                else { result = try await stack.status(checkPages: true, detectedPHP: installations) }
                await self?.finishStatusCheck(status: result, error: nil)
            } catch {
                await self?.finishStatusCheck(status: nil, error: appText("dashboardModel.cannot-check-service-status"))
            }
        }
        statusTimeoutTask = Task { [weak self, statusTimeout] in
            do { try await Task.sleep(for: statusTimeout) }
            catch { return }
            self?.statusError = appText("dashboardModel.service-status-check-timed-out")
            self?.invalidateStatusCheck()
        }
    }

    private func invalidateStatusCheck() {
        statusRefreshRequested = false
        statusTask?.cancel()
        statusTimeoutTask?.cancel()
        statusTimeoutTask = nil
    }

    private func finishStatusCheck(status: StackStatus?, error: String?) {
        // Keep the worker registered until it exits, even if a filesystem read ignores cancellation.
        let invalidated = statusTask?.isCancelled == true
        let retry = statusRefreshRequested
        invalidateStatusCheck()
        statusTask = nil
        if invalidated {
            if retry { checkStatus(retryDatabaseObservation: false) }
            return
        }
        if let status {
            sitesAwaitingStatus.removeAll()
            self.status = status
            if let database = status.services.first(where: { $0.service == "mariadb" }) {
                observeDatabaseAdmin(.stack, state: database.state, at: database.checkedAt)
            }
        }
        statusError = error
    }

    func safeError(_ error: Error) async -> String {
        let mampFailure = error as? MAMPImportFailure
        var message = mampFailure?.body ?? error.localizedDescription
        if error is MariaDBRestartRequired || (error as? ShutdownSaveFailure)?.requiresDatabaseRestart == true
            || mampFailure?.requiresDatabaseRestart == true {
            message += appText("dashboardModel.click-stop-when-you-can-take-sites")
        }
        return await Task.detached { [stack, message] in
            restoreDisplayText(stack.redacted(message))
        }.value
    }

    private static func background<T: Sendable>(_ stack: LocalStack,
                                                 _ action: @escaping @Sendable (LocalStack) throws -> T) async throws -> T {
        let language = Localization.languageOverride
        return try await Task.detached(priority: .userInitiated) {
            try Localization.$languageOverride.withValue(language) { try action(stack) }
        }.value
    }
}

struct RedmineInstallationProgress {
    var locale: String?
    var stages: [String] = []
    var failure: String?
    var complete = false

    var currentStage: String { stages.last ?? appText("redmine.install-preparing") }
}

extension DashboardModel {
    private static var redmineCLI: URL {
        let gui = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return gui.deletingLastPathComponent().appending(path: "localredmine")
    }

    func redmineCreationPreflight() async throws -> RedmineDependencies {
        try await Self.background(stack) { try $0.redmineDependencies() }
    }

    func redmineIsInstalled(_ site: DashboardSite) -> Bool {
        redmineRuntimeStates[site.id]?.installed == true
    }

    func checkRedmineUpdates(_ site: DashboardSite) async throws -> RedmineUpdateCheck {
        try await Self.background(stack) { stack in
            #if DEBUG
            // Preview the candidate and backup picker only. Trials still verify their own source.
            if let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOT_RELEASES"], !path.isEmpty {
                return try stack.withRedmineTrialFixture(URL(fileURLWithPath: path)) {
                    try stack.checkRedmineUpdates(id: site.id, expectedCreationID: site.redmineCreationID)
                }
            }
            #endif
            return try stack.checkRedmineUpdates(id: site.id, expectedCreationID: site.redmineCreationID)
        }
    }

    func redmineTrialBackups(_ site: DashboardSite) async throws -> RedmineTrialSelection {
        try await Self.background(stack) {
            try $0.redmineTrialSelection(id: site.id, expectedCreationID: site.redmineCreationID)
        }
    }

    func tryRedmineUpdate(_ site: DashboardSite, testID: String, generation: UUID,
                          candidate: RedmineDistribution, cipherKey: URL?) {
        guard !busy else { return }
        redmineTrialProgress = nil
        let executable = Self.redmineCLI
        update(appText("redmine.trial.action"), selectOnSuccess: { $0.redmineTrialProgress?.site }) { stack, model in
            let (events, updates) = AsyncStream<RedmineTrial>.makeStream()
            let worker = Task.detached(priority: .userInitiated) {
                defer { updates.finish() }
                try stack.tryRedmineUpdate(id: site.id, generation: generation, expectedCandidate: candidate,
                    expectedCreationID: site.redmineCreationID, expectedTestID: testID, executable: executable,
                    cipherKey: cipherKey, handleSignals: false) { updates.yield($0) }
            }
            for await event in events { model.redmineTrialProgress = event }
            try await worker.value
        }
    }

    func removeRedmineTrial(_ site: DashboardSite) {
        update(appText("redmine.trial.remove")) { stack, model in
            let removed = try await Self.background(stack) {
                try $0.removeRedmineTrial(id: site.id, expectedCreationID: site.redmineCreationID)
            }
            if removed {
                model.redmineTrialProgress = RedmineTrialPresentation.progress(model.redmineTrialProgress, afterRemoving: site.id)
            }
        }
    }

    func generationCopies(_ id: String, creationID: UUID) async throws -> RedmineGenerationListing {
        try await Self.background(stack) { try $0.redmineGenerationCopies(id: id, creationID: creationID) }
    }

    nonisolated static func inspectCopy(_ copy: RedmineGenerationCopy, site: String, creationID: UUID,
                                        stack: LocalStack, cancellation: RedmineImportCancellation,
                                        reporter: RedmineRestoreReporter? = nil) -> RedmineGenerationVerification {
        stack.verifyRedmineGeneration(id: site, generation: copy.generation, source: copy.source,
            creationID: creationID, cancellation: cancellation, reporter: reporter)
    }

    // Do not use update() here. Its post-operation refresh can recover or clean up site state.
    func verifyGeneration(_ copy: RedmineGenerationCopy, site: String, creationID: UUID) {
        guard !busy else { return }
        let progress = RestoreProgress(site: site, importing: false, operation: .verify)
        let cancellation = RedmineImportCancellation()
        verificationCancellation = cancellation
        verificationProgress = progress
        verificationResult = nil
        operation = appText("redmine.verify")
        task = Task { [stack] in
            let (events, updates) = AsyncStream<RestoreEvent>.makeStream()
            let language = Localization.languageOverride
            let worker = Task.detached(priority: .userInitiated) {
                defer { updates.finish() }
                let reporter = RedmineRestoreReporter(id: progress.id) { updates.yield($0) }
                return Localization.$languageOverride.withValue(language) {
                    Self.inspectCopy(copy, site: site, creationID: creationID, stack: stack,
                                     cancellation: cancellation, reporter: reporter)
                }
            }
            for await event in events { verificationProgress?.receive(event) }
            verificationResult = await worker.value
            verificationProgress = nil
            verificationCancellation = nil
            operation = nil
            task = nil
        }
    }

    func cancelVerification() { verificationCancellation?.cancel() }
    func clearVerification() { verificationResult = nil }

    private enum RestoreUpdate: Sendable {
        case destination(UUID)
        case step(RestoreEvent)
        case backup(RedmineGeneration)
    }

    private func runRestore<T: Sendable>(_ stack: LocalStack, id: UUID,
        action: @escaping @Sendable (LocalStack, RedmineRestoreReporter) throws -> T) async throws -> T {
        let (events, updates) = AsyncStream<RestoreUpdate>.makeStream()
        let language = Localization.languageOverride
        let worker = Task.detached(priority: .userInitiated) {
            defer { updates.finish() }
            let reporter = RedmineRestoreReporter(id: id,
                destination: { updates.yield(.destination($0)) }, backup: { updates.yield(.backup($0)) }) {
                updates.yield(.step($0))
            }
            return try Localization.$languageOverride.withValue(language) { try action(stack, reporter) }
        }
        for await event in events where restoreProgress?.id == id {
            switch event {
            case .destination(let creation): restoreProgress?.importCreationID = creation
            case .step(let value): restoreProgress?.receive(value)
            case .backup(let generation): restoreProgress?.backup = generation
            }
        }
        do {
            let result = try await worker.value
            if restoreProgress?.id == id { restoreProgress?.succeed() }
            return result
        } catch {
            let reason = await safeError(error)
            if restoreProgress?.id == id { restoreProgress?.recordFailure(error, redacted: reason) }
            throw error
        }
    }

    func closeRestore(_ id: UUID) {
        guard restoreProgress?.id == id, restoreProgress?.end != nil else { return }
        restoreProgress = nil
    }

    func migrateRedmine(_ file: URL, id: String, name: String?, key: URL?, withoutKey: Bool) {
        guard !busy else { return }
        let progress = RestoreProgress(site: id, importing: true)
        restoreProgress = progress
        update(appText("redmine.import.title"), selectOnSuccess: { _ in id }) { stack, model in
            let warnings = try await model.runRestore(stack, id: progress.id) { stack, reporter in
                var warnings: [String] = []
                try stack.importRedmineGeneration(from: file, id: id, name: name, cipherKey: key,
                    withoutCipherKey: withoutKey, warning: { warnings.append(restoreDisplayText($0)) }, reporter: reporter)
                return warnings
            }
            model.restoreProgress?.warnings = warnings
            if !warnings.isEmpty {
                model.message = warnings.joined(separator: "\n")
                model.messageNeedsAttention = true
            }
        }
    }

    func suggestedRedmineImportID(from file: URL, generation: Bool,
                                  perform: @escaping @Sendable (LocalStack, URL, Bool) throws -> String = {
                                      try $0.suggestedRedmineImportID(from: $1, generation: $2)
                                  }) async throws -> String {
        try await Self.background(stack) { try perform($0, file, generation) }
    }

    func redmineImportRecords() async throws -> [RedmineImportProgress] {
        try await Self.background(stack) { stack in
            stack.redmineImportDisplayRecords().map { $0.forDashboard(stack) }
        }
    }

    private enum ImportEvent: Sendable {
        case status(RedmineImportProgress)
        case step(RestoreEvent)
    }

    func importRedmine(_ folder: URL?, id: String, name: String?, retry: Bool,
                       cancellation: RedmineImportCancellation, checkOnly: Bool = false,
                       step: @escaping (RestoreEvent) -> Void = { _ in }, operationID: UUID = UUID(),
                       perform: (@Sendable (LocalStack, (RedmineImportProgress) -> Void) throws -> RedmineImportReport)? = nil,
                       progress: @escaping (RedmineImportProgress) -> Void) async throws -> RedmineImportReport {
        // Register before yielding. Closing the sheet must not detach the import
        // from quit, and cancelling it must not cancel the subsequent backup.
        guard !busy else { throw CancellationError() }
        operation = appText(checkOnly ? "progress.inspect.running" : "progress.import.running")
        hyperVProgress = RestoreProgress(site: id, importing: true, id: operationID, operation: .hyperV(checkOnly: checkOnly))
        importCancellation = cancellation
        let job = Task {
            defer {
                hyperVProgress = nil
                importCancellation = nil
                cancellingSave = false
                operation = nil
                task = nil
            }
            return try await performHyperVImport(folder, id: id, name: name, retry: retry, cancellation: cancellation,
                                                checkOnly: checkOnly, step: step, operationID: operationID,
                                                perform: perform, progress: progress)
        }
        task = Task { _ = await job.result }
        return try await job.value
    }

    private func performHyperVImport(_ folder: URL?, id: String, name: String?, retry: Bool,
                                    cancellation: RedmineImportCancellation, checkOnly: Bool,
                                    step: (RestoreEvent) -> Void, operationID: UUID,
                                    perform: (@Sendable (LocalStack, (RedmineImportProgress) -> Void) throws -> RedmineImportReport)?,
                                    progress: (RedmineImportProgress) -> Void) async throws -> RedmineImportReport {
        let (events, updates) = AsyncStream<ImportEvent>.makeStream()
        let worker = Task.detached(priority: .userInitiated) { [stack] in
            defer { updates.finish() }
            if let perform { return try perform(stack) { updates.yield(.status($0)) } }
            let reporter = RedmineRestoreReporter(id: operationID) { updates.yield(.step($0)) }
            if checkOnly, let folder {
                return stack.checkRedmineImport(from: folder, id: id, name: name, cancellation: cancellation, reporter: reporter)
            }
            return try stack.importRedmine(from: folder, id: id, name: name, retry: retry, cancellation: cancellation, reporter: reporter) {
                updates.yield(.status($0))
            }
        }
        for await event in events {
            switch event {
            case .status(let value):
                if value.failure == nil { progress(value) }
                else { progress(await Task.detached { [stack] in value.forDashboard(stack) }.value) }
            case .step(let value):
                hyperVProgress?.receive(value)
                step(value)
            }
        }
        let result = try await worker.value
        if !result.passed { return await Task.detached { [stack] in result.forDashboard(stack) }.value }
        if !checkOnly {
            await refreshConfiguration(selecting: id)
        }
        return result
    }

    func discardRedmineImport(_ id: String) async throws {
        try await Self.background(stack) { try $0.discardRedmineImport(id: id) }
    }

    func createRedmine(id: String, name: String?, locale: String,
                       readDependencies: @escaping @Sendable (LocalStack) throws -> RedmineDependencies = { try $0.redmineDependencies() },
                       provision: (@MainActor (LocalStack) async -> Void)? = nil) {
        update(appText("dashboardModel.creating-site")) { stack, model in
            try validateRedmineLocale(locale)
            let report = try await Self.background(stack, readDependencies)
            if !report.reasons.isEmpty {
                model.alertText = (report.reasons + [report.installCommand].compactMap { $0 }).joined(separator: "\n")
                return
            }
            try await Self.background(stack) { try $0.createSite(id: id, kind: .redmine, name: name) }
            await model.refreshConfiguration(selecting: id)
            if let provision {
                await provision(stack)
            } else {
                await model.installRedmine(id, locale: locale)
            }
        }
    }

    func retryRedmineInstallation(_ id: String, locale: String? = nil) {
        update(appText("redmine.install")) { _, model in
            await model.installRedmine(id, locale: locale ?? model.redmineInstallations[id]?.locale)
        }
    }

    private func installRedmine(_ id: String, locale: String?) async {
        let executable = Self.redmineCLI
        let (events, progress) = AsyncStream<String>.makeStream()
        redmineInstallations[id] = RedmineInstallationProgress(locale: locale)
        let worker = Task.detached(priority: .userInitiated) { [stack, progress] in
            defer { progress.finish() }
            try stack.installRedmine(id: id, locale: locale) { progress.yield($0) }
            progress.yield(appText("redmine.install-http"))
            try stack.startRedmine(id: id, executable: executable)
        }
        for await line in events {
            redmineInstallations[id]?.stages.append(line)
        }
        do {
            try await worker.value
            redmineInstallations[id]?.complete = true
            message = appText("redmine.install-done")
        } catch {
            let reason = await safeError(error)
            redmineInstallations[id]?.failure = reason
            message = reason
            messageNeedsAttention = true
        }
    }

    func redmineHistory(_ site: DashboardSite) -> RedmineSharedHistory? {
        redmineHistories[.init(id: "redmine:" + site.id, creationID: site.redmineCreationID)]
    }

    func hasRedmineBackup(_ site: DashboardSite) -> Bool {
        redmineHistory(site)?.headGenerations.isEmpty == false
    }

    func redmineStatusLabel(_ site: DashboardSite) -> String {
        if let stage = site.redmineUnregistrationStage, redmineRegistryError == nil {
            return RedmineRegistrationPresentation.label(stage)
        }
        return redmineServiceState(site).label(canRestore: hasRedmineBackup(site))
    }

    func redmineServiceState(_ site: DashboardSite) -> RedmineServicePresentation {
        if let state = saveProgress(site)?.saveService { return state }
        if let creation = site.redmineCreationID, pausedSites.contains(creation),
           saveProgress(site)?.end != nil || saves[site.id] == nil {
            return .pausedForSave
        }
        if redmineRegistryError != nil { return .unavailable }
        if redmineTransition?.id == site.id, let transition = redmineTransition { return transition.state }
        if let progress = redmineInstallations[site.id], !progress.complete {
            if progress.failure == nil { return .installing }
            if redmineRuntimeStates[site.id]?.state == .installRequired { return .installFailed }
        }
        let target = adminTargets.first { $0.identity.id == "redmine:" + site.id }
        if let target, target.identity.creationID != site.redmineCreationID { return .unavailable }
        if target?.notInstalled == true { return .installRequired }
        let state = redmineRuntimeStates[site.id]?.state ?? .checking
        if state == .installRequired && target?.unavailableReason != nil { return .unavailable }
        if state == .stopped || state == .unresponsive, let components = redmineRuntimeStates[site.id]?.components,
           [components.apache, components.puma, components.mariaDB].contains(where: { $0.state == .unverified }) {
            return .unavailable
        }
        if state == .stopped, let failure = redmineServiceFailures[site.id],
           failure.action == .start || failure.action == .restart {
            return .startupFailed
        }
        return state
    }

    func redmineServiceError(_ site: DashboardSite) -> String? {
        if let redmineRegistryError { return redmineRegistryError }
        let observation = redmineRuntimeStates[site.id]
        let failure = redmineServiceFailures[site.id]?.message
        if let failure, observation?.state == .unavailable, let reason = observation?.error, !failure.contains(reason) {
            return failure + "\n" + reason
        }
        if let failure { return failure }
        if let error = observation?.error { return error }
        guard redmineServiceState(site) == .unavailable,
              let target = adminTargets.first(where: { $0.identity.id == "redmine:" + site.id }) else { return nil }
        if target.identity.creationID != site.redmineCreationID { return appText("redmine.registration-changed") }
        return target.unavailableReason ?? appText("redmine.component-unverified-reason")
    }

    func redmineMariaDBState(_ site: DashboardSite) -> RedmineServicePresentation {
        guard site.redmineUnregistrationStage == nil else { return .unavailable }
        if let transition = redmineTransition, transition.id == site.id { return transition.mariaDB }
        return redmineRuntimeStates[site.id]?.mariaDBState ?? .checking
    }

    func redmineComponents(_ site: DashboardSite) -> RedmineComponents? {
        if redmineRegistryError != nil || adminTargets.contains(where: {
            $0.identity.id == "redmine:" + site.id && $0.identity.creationID != site.redmineCreationID
        }) { return nil }
        if let transition = redmineTransition, transition.id == site.id { return transition.components }
        return redmineRuntimeStates[site.id]?.components
    }

    private func observeRedmineComponents(_ id: String) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self, stack, readRedmineMariaDB] in
            while !Task.isCancelled {
                let state: RedmineServicePresentation
                do { state = try await readRedmineMariaDB(stack, id) ? .running : .stopped }
                catch { state = .checking }
                let components = try? stack.redmineComponentsDuringOperation(id: id)
                guard let self else { return }
                await self.setRedmineComponentsDuringControl(components, mariaDB: state, for: id)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func setRedmineComponentsDuringControl(_ components: RedmineComponents?,
                                                   mariaDB state: RedmineServicePresentation, for id: String) {
        guard !Task.isCancelled, let transition = redmineTransition,
              transition.id == id, transition.mariaDB != state || transition.components != components else { return }
        redmineTransition = (id, transition.state, state, components)
        guard transition.mariaDB != state else { return }
        if let target = adminTargets.first(where: { $0.identity.id == "redmine:" + id })?.identity {
            observeDatabaseAdmin(target, state: state == .running ? .running : state == .stopped ? .stopped : nil)
        }
    }

    func canRestoreGeneration(_ site: DashboardSite, status: RedmineStatus) -> Bool {
        guard configuration?.dataFolder.hasRegistry == true else { return canRestoreLocal(site, status: status) }
        return !busy && !status.restoreRecoveryRequired &&
            (status.unregistration == nil || status.unregistration?.stage == .unregistered)
    }

    func canRestoreLocal(_ site: DashboardSite, status: RedmineStatus) -> Bool {
        configuration?.dataFolder.allowsLocalRestore == true && !site.registrationMismatch &&
        status.site == site.id && status.localVerifiedGenerations?.isEmpty == false &&
        status.installed && status.unregistration == nil && !status.restoreRecoveryRequired &&
        !status.responding && status.services.isEmpty && status.supervisorPID == nil &&
        !status.agentLoaded && status.scope == nil && status.scopeOperationState == nil &&
        redmineServiceState(site) == .stopped && !busy
    }

    func canControlRedmine(_ site: DashboardSite, action: RedmineControl) -> Bool {
        (action == .stop || (configuration?.dataFolder.hasRegistry == true && !site.registrationMismatch)) &&
        (site.redmineTrial == nil || site.redmineTrial?.outcome == .succeeded || action == .stop) &&
        redmineRegistryError == nil && redmineServiceState(site) != .pausedForSave &&
        redmineRuntimeStates[site.id]?.permits(action, busy: busy, unregistering: site.redmineUnregistrationStage != nil) == true
    }

    private func refreshRedmineRuntime() {
        let ids = configuration?.sites.filter { $0.kind == .redmine && $0.redmineUnregistrationStage == nil }.map(\.id) ?? []
        if let task = redmineRuntimeTask {
            if task.isCancelled { redmineRuntimeRefreshRequested = true }
            return
        }
        redmineRuntimeStates = redmineRuntimeStates.filter { ids.contains($0.key) }
        redmineServiceFailures = redmineServiceFailures.filter { ids.contains($0.key) }
        let folder = configuration?.dataFolder
        let conflicts = configuration?.sites.filter(\.registrationMismatch).map(\.id)
        redmineRuntimeTask = Task.detached(priority: .utility) { [weak self, stack, readRedmineRuntime] in
            let targets: [DatabaseAdminRedmineTarget]
            do {
                if stack.redmineOnly, let folder {
                    let snapshot = try stack.redmineDashboard()
                    if snapshot.dataFolder != folder || snapshot.sites.filter(\.registrationMismatch).map(\.id) != conflicts {
                        await self?.reloadDataFolder()
                        return
                    }
                }
                targets = folder?.hasRegistry == false ? [] : try stack.databaseAdminRedmineTargets()
            } catch is LocalLockTimeout {
                // A writer may be between registration and installation. Keep the last observation.
                await self?.finishRedmineRuntime()
                return
            } catch {
                await self?.redmineRegistryReadFailed(stack.redacted(error.localizedDescription))
                await self?.finishRedmineRuntime()
                return
            }
            let instance = stack.databaseAdminRunningTarget()
            await self?.setDatabaseAdminRuntime(targets, instance: instance)
            let observedIDs = Set(ids + targets.filter { $0.unavailableReason == nil }.map {
                String($0.identity.id.dropFirst("redmine:".count))
            })
            for id in observedIDs.sorted() {
                guard !Task.isCancelled else { break }
                let state: RedmineServiceObservation
                var runtime: RedmineDashboardRuntime?
                do {
                    let result = try readRedmineRuntime(stack, id)
                    runtime = result
                    state = RedmineServiceObservation(runtime: result)
                }
                catch {
                    let components = try? stack.redmineComponentsForDashboard(id: id, after: error)
                    state = RedmineServiceObservation(error: stack.redacted(
                        RedmineServiceObservation.withServiceGuidance(error.localizedDescription)
                    ), components: components)
                }
                guard !Task.isCancelled else { break }
                let target = targets.first { $0.identity.id == "redmine:" + id }?.identity
                await self?.setRedmineRuntime(state, runtime: runtime, for: id, target: target)
            }
            await self?.finishRedmineRuntime()
        }
    }

    private func setRedmineRuntime(_ observation: RedmineServiceObservation, runtime: RedmineDashboardRuntime?,
                                   for id: String, target: DatabaseAdminTargetIdentity?) {
        guard redmineRuntimeTask?.isCancelled == false,
              adminTargets.first(where: { $0.identity.id == "redmine:" + id })?.identity == target else { return }
        if observation.state == .running, saves[id]?.end != nil, saves[id]?.run?.recovery == .failed {
            saves[id]?.serviceReconfirmed = true
        }
        if redmineRuntimeStates[id] != observation { redmineRuntimeStates[id] = observation }
        if let target {
            observeDatabaseAdmin(target, state: observation.mariaDBState == .running ? .running :
                                 observation.mariaDBState == .stopped ? .stopped : nil,
                                 redmineRunning: runtime?.responding, scope: runtime?.scope)
        }
        if let failure = redmineServiceFailures[id],
           (failure.action == .stop ? observation.state == .stopped : observation.state == .running) {
            redmineServiceFailures.removeValue(forKey: id)
        }
    }

    private func reloadDataFolder() {
        finishRedmineRuntime()
        if !Task.isCancelled && !busy { reloadSites() }
    }

    private func finishRedmineRuntime() {
        redmineRuntimeTask = nil
        if redmineRuntimeRefreshRequested {
            redmineRuntimeRefreshRequested = false
            if !busy { refreshRedmineRuntime() }
        }
    }

    private func redmineRegistryReadFailed(_ reason: String) {
        guard !Task.isCancelled else { return }
        redmineRegistryError = appText("redmine.registry-reload-failed", reason)
        if !adminTargets.isEmpty { setDatabaseAdminTargets([]) }
    }

    func readRedmineStatus(_ site: DashboardSite, previous: RedmineStatus?) async throws -> (RedmineStatus, Result<RedmineLANNetwork, Error>?) {
        #if DEBUG
        if let screenshotStatus, screenshotStatus.site == site.id { return (screenshotStatus, nil) }
        #endif
        let history = redmineHistory(site)
        return try await Self.background(stack) {
            let status = try $0.redmineStatusForDashboard(id: site.id, expectedCreationID: site.redmineCreationID,
                                                          sharedHistory: history, previousStatus: previous)
            let network = status.trial == nil && status.installed && status.unregistration == nil && !status.restoreRecoveryRequired
                ? Result { try RedmineLANNetwork.current() } : nil
            return (status, network)
        }
    }

    func redmineUnregistrationPlan(_ id: String) async throws -> RedmineUnregistrationPlan {
        try await Self.background(stack) { try $0.redmineUnregistrationPlan(id: id) }
    }

    func unregisterRedmine(_ id: String, plan: RedmineUnregistrationPlan? = nil) {
        update(appText("redmine.unregister-site")) { stack, model in
            model.redmineLANVerified.remove(id)
            model.redmineInstallations.removeValue(forKey: id)
            _ = try await Self.background(stack) { try $0.unregisterRedmine(id: id, confirming: plan) }
        }
    }

    func cancelRedmineUnregistration(_ id: String) {
        execute(appText("redmine.unregister-cancel")) { try $0.cancelRedmineUnregistration(id: id) }
    }

    func reattachRedmine(_ id: String) {
        execute(appText("redmine.reattach")) { try $0.reattachRedmine(id: id) }
    }

    func controlRedmine(_ id: String, action: RedmineControl, expectedCreationID: UUID? = nil) {
        guard !busy else { return }
        switch action {
        case .start, .restart: redmineTransition = (id, .starting, .checking, nil)
        case .stop: redmineTransition = (id, .stopping, .checking, nil)
        default: break
        }
        let executable = Self.redmineCLI
        let recoveryID = action == .recover && restoreProgress?.site == id && restoreProgress?.failure != nil
            ? restoreProgress?.id : nil
        update(appText(action.key), observeDatabaseAfter: action == .start || action == .restart || action == .stop) { stack, model in
            if action == .stop { model.message = nil }
            model.redmineLANVerified.remove(id)
            model.redmineServiceFailures.removeValue(forKey: id)
            defer {
                model.redmineRuntimeStates.removeValue(forKey: id)
                model.redmineTransition = nil
            }
            do {
                let observation = model.redmineTransition.map { _ in model.observeRedmineComponents(id) }
                defer { observation?.cancel() }
                if let runRedmineControl = model.runRedmineControl {
                    try await runRedmineControl(id, action, expectedCreationID)
                } else {
                    let stopResult: RedmineStopResult? = try await Self.background(stack) {
                        switch action {
                        case .start: try $0.startRedmine(id: id, expectedCreationID: expectedCreationID, executable: executable)
                        case .stop: return try $0.stopRedmine(id: id, expectedCreationID: expectedCreationID)
                        case .restart: try $0.restartRedmine(id: id, expectedCreationID: expectedCreationID, executable: executable)
                        case .register: try $0.registerRedmineAgent(id: id, executable: executable)
                        case .unregister: try $0.unregisterRedmineAgent(id: id)
                        case .recover: try $0.recoverRedmineRestore(id: id, executable: executable)
                        }
                        return nil
                    }
                    if let stopResult { model.showRedmineStopResult(stopResult) }
                }
                if let recoveryID, model.restoreProgress?.id == recoveryID {
                    model.restoreProgress?.recovery = .returned
                    model.message = nil
                    model.messageNeedsAttention = false
                }
            } catch {
                if let recoveryID, model.restoreProgress?.id == recoveryID {
                    model.restoreProgress?.recovery = .failed(RestoreCause(error))
                }
                guard action == .start || action == .restart || action == .stop else { throw error }
                var message = await model.safeError(error)
                if action == .start || action == .restart {
                    message = RedmineServiceObservation.withServiceGuidance(message)
                }
                model.redmineServiceFailures[id] = (action, message)
                model.alertText = message
                model.message = message
                model.messageNeedsAttention = true
            }
        }
    }

    func showRedmineStopResult(_ result: RedmineStopResult) {
        switch result {
        case .stopped: break
        case .database(let reason): message = reason
        case .unregistration(let reason):
            alertText = reason
            message = reason
            messageNeedsAttention = true
        }
    }

    // Publish the task before yielding so quit can wait for exactly this attempt.
    func runScheduledSave(_ id: String, creation: UUID,
                          perform: @escaping @Sendable (RedmineSaveCancellation, RedmineRestoreReporter) throws -> RedmineSaveResult?)
        async -> Result<RedmineSaveResult?, Error> {
        guard !busy else { return .success(nil) }
        backupMonitor.saving = true
        let save = Task { await trackSave(id, creation: creation, trigger: .periodic, perform: perform) }
        periodicSave = save
        defer {
            periodicSave = nil
            backupMonitor.saving = false
        }
        return await save.value
    }

    private func trackSave(_ id: String, creation: UUID?, trigger: RedmineRun.Trigger,
                           perform: @escaping @Sendable (RedmineSaveCancellation, RedmineRestoreReporter) throws -> RedmineSaveResult?)
        async -> Result<RedmineSaveResult?, Error> {
        let previous = saves[id]
        let progress = RestoreProgress(site: id, importing: false, operation: .save(trigger), creationID: creation)
        saves[id] = progress
        if quitState == .preparing { quitWaitingFor = id }
        let token = RedmineSaveCancellation()
        activeCancellation = token
        if cancellingSave { token.cancel() }
        defer { activeCancellation = nil }
        let (events, updates) = AsyncStream<RestoreEvent>.makeStream()
        let language = Localization.languageOverride
        let worker = Task.detached(priority: trigger == .periodic ? .utility : .userInitiated) {
            defer { updates.finish() }
            let reporter = RedmineRestoreReporter(id: progress.id) { updates.yield($0) }
            return Result { try Localization.$languageOverride.withValue(language) { try perform(token, reporter) } }
        }
        for await event in events { saves[id]?.receive(event) }
        let result = await worker.value
        switch result {
        case .success(nil): saves[id] = previous
        case .success(let result?):
            if let reason = result.publicationError {
                saves[id]?.recordFailure(redacted: reason)
            } else { finishSave(id) }
        case .failure(let error):
            let reason = await safeError(error)
            saves[id]?.recordFailure(error, redacted: reason)
        }
        return result
    }

    func saveRedmine(_ id: String, handoffFrom creationID: UUID? = nil) {
        update(appText(creationID == nil ? "redmine.save" : "redmine.save-to-shared")) { stack, model in
            let creation = creationID ?? model.configuration?.sites.first { $0.id == id }?.redmineCreationID
            let outcome = await model.trackSave(id, creation: creation, trigger: creationID == nil ? .manual : .handoff) {
                try stack.saveRedmine(id: id, handoffFrom: creationID, cancellation: $0, reporter: $1)
            }
            guard case .success(let result?) = outcome, model.saves[id]?.needsAttention != true else { return }
            model.message = result.published
                ? appText("redmine.saved-and-published") + (creationID == nil ? "" : "\n" + appText("redmine.handoff-after-save"))
                : appText("redmine.saved-locally", result.publicationError ?? appText("redmine.unknown"))
            model.messageNeedsAttention = !result.published
        }
    }

    func openRedmineBackupFolder(_ id: String, creationID: UUID) {
        update(appText("redmine.open-backup-folder")) { stack, model in
            let folder = try await Self.background(stack) { try $0.redmineBackupFolder(id: id, creationID: creationID) }
            if !NSWorkspace.shared.open(folder) { model.alertText = appText("redmine.open-backup-folder-failed") }
        }
    }

    func publishRedmine(_ id: String, generation: UUID) {
        update(appText("redmine.publish")) { stack, model in
            let creation = model.configuration?.sites.first { $0.id == id }?.redmineCreationID
            let result = await model.trackSave(id, creation: creation, trigger: .publish) { token, reporter in
                try stack.publishRedmine(id: id, generation: generation, cancellation: token, reporter: reporter).last
            }
            guard case .success(.some) = result else { return }
            model.message = appText("redmine.published") + "\n" + appText("redmine.handoff-after-save")
        }
    }

    func restoreRedmine(_ id: String, generation: UUID, key: URL?, withoutKey: Bool = false) {
        guard !busy else { return }
        let localOnly = configuration?.dataFolder.allowsLocalRestore == true
        let creation = configuration?.sites.first { $0.id == id }?.redmineCreationID
        let progress = RestoreProgress(site: id, importing: false, creationID: creation)
        restoreProgress = progress
        let executable = Self.redmineCLI
        update(appText("redmine.restore"), observeDatabaseAfter: true) { stack, model in
            model.redmineLANVerified.remove(id)
            let result = try await model.runRestore(stack, id: progress.id) { stack, reporter in
                try stack.restoreRedmine(id: id, generation: generation, executable: executable,
                                         expectedCreationID: creation, localOnly: localOnly,
                                         cipherKey: key, withoutCipherKey: withoutKey, reporter: reporter)
            }
            let warnings = result.warnings.map(restoreDisplayText)
            model.restoreProgress?.warnings = warnings
            let summary = result.previousDataAvailable == false ? appText("redmine.restored-first-installation")
                : appText("redmine.restored", restoreDisplayText(result.backup.path))
            model.message = ([summary] + warnings).joined(separator: "\n")
            model.messageNeedsAttention = !result.warnings.isEmpty
        }
    }

    func verifyRedmineLAN(_ site: DashboardSite) {
        guard let creation = site.redmineCreationID else { return }
        update(appText("redmine.verify-password")) { stack, model in
            model.redmineLANVerified.remove(site.id)
            try await Self.background(stack) { try $0.verifyRedmineLANPassword(id: site.id, expectedCreationID: creation) }
            model.redmineLANVerified.insert(site.id)
        }
    }

    func configureRedmineLAN(_ site: DashboardSite, settings: RedmineLANSettings, input: RedmineLANInput?) {
        guard let creation = site.redmineCreationID else { return }
        update(appText("redmine.lan")) { stack, model in
            let deferred = try await Self.background(stack) {
                try $0.configureRedmineLAN(id: site.id, expectedCreationID: creation) { saved in
                    saved.enabled = settings.enabled
                    saved.mode = settings.mode
                    saved.interface = settings.interface
                    if let input { saved.manual = try input.configuration() }
                }
            }
            model.redmineLANVerified.remove(site.id)
            model.message = appText(deferred ? "redmine.lan-saved-next" : "redmine.lan-saved")
        }
    }

    func disableRedmineLAN(_ site: DashboardSite) {
        guard let creation = site.redmineCreationID else { return }
        update(appText("redmine.disable-lan")) { stack, model in
            let deferred = try await Self.background(stack) {
                try $0.configureRedmineLAN(id: site.id, expectedCreationID: creation) { $0.enabled = false }
            }
            model.redmineLANVerified.remove(site.id)
            model.message = appText(deferred ? "redmine.lan-saved-next" : "redmine.lan-saved")
        }
    }

    func showRedmineLog(_ id: String, service: RedmineLogService) {
        update(appText("dashboardModel.loading-logs")) { stack, model in
            let tail = try await Self.background(stack) { try $0.redmineLogs(id: id, service: service) }
            model.log = LogContent(id: "redmine." + service.rawValue, text: tail)
        }
    }

    private func setDatabaseAdminTargets(_ targets: [DatabaseAdminRedmineTarget], fillLaunchTarget: Bool = true) {
        for old in adminTargets {
            let current = targets.first { $0.identity == old.identity }
            guard current == nil || (old.unavailableReason == nil && current?.unavailableReason != nil) ||
                    old.restorePending != current?.restorePending else { continue }
            adminStatuses[old.identity] = nil
            adminObservations[old.identity] = nil
            adminCheckedAt[old.identity] = nil
            adminConnections[old.identity] = nil
            adminObservationErrors[old.identity] = nil
            adminMessages[old.identity] = nil
            redmineRuntimeStates[String(old.identity.id.dropFirst("redmine:".count))] = nil
        }
        if let name = targets.first(where: { $0.identity == databaseAdminSelection })?.name {
            selectedDatabaseAdminName = name
        }
        adminTargets = targets
        if stack.redmineOnly, databaseAdminSelection == .stack,
           let site = databaseAdminSites.first(where: { $0.identity.id == selected.map { "redmine:" + $0 } })
                ?? databaseAdminSites.first {
            databaseAdminSelection = site.identity
            selectedDatabaseAdminName = site.name
        }
        if fillLaunchTarget, launchChoice.redmine, launchChoice.target == nil,
           let site = selectedSite, let target = launchTarget(for: site) {
            launchChoice.target = target.identity
            launchChoice.name = target.name
            saveLaunchChoice()
        }
    }

    private func setDatabaseAdminRuntime(_ targets: [DatabaseAdminRedmineTarget], instance: DatabaseAdminTargetIdentity?) {
        guard !Task.isCancelled, redmineRegistryError == nil else { return }
        setDatabaseAdminTargets(targets)
        guard !busy, !databaseAdminWorking else { return }
        adminWebObservation = (instance, Date())
        if dashboardObservesDatabase, let status = databaseAdminStatus,
           instance != databaseAdminInstance || databaseWebStatusDisagrees(status, with: instance) {
            invalidateDatabaseStatus(databaseAdminSelection)
        } else if !databaseAdminChecking {
            databaseAdminInstance = instance
        }
    }

    private func databaseWebStatusDisagrees(_ checked: DatabaseAdminStatus,
                                            with instance: DatabaseAdminTargetIdentity?) -> Bool {
        if let instance { return instance.id != checked.instanceTarget }
        return checked.instanceRunning
    }

    private func observeDatabaseAdmin(_ target: DatabaseAdminTargetIdentity, state: ServiceState?, at date: Date = Date(),
                                      redmineRunning: Bool? = nil, scope: RedmineScope? = nil) {
        let previous = adminObservations[target]
        let observation = DatabaseObservation(state: state, date: date, redmineRunning: redmineRunning, scope: scope)
        adminObservations[target] = observation
        if let status = adminStatuses[target], databaseStatusDisagrees(status, target: target, with: observation, after: previous) {
            invalidateDatabaseStatus(target)
        } else if state != .running, adminConnections[target]?.configured == true {
            adminConnections[target] = nil
        }
    }

    private func databaseStatusDisagrees(_ checked: DatabaseAdminStatus, target: DatabaseAdminTargetIdentity,
                                        with light: DatabaseObservation, after previous: DatabaseObservation?) -> Bool {
        if let running = light.redmineRunning {
            if (previous == nil || previous?.scope != light.scope), checked.permissions?.scope != light.scope { return true }
            if let priorRunning = previous?.redmineRunning, priorRunning != running, previous?.scope == light.scope {
                return true
            }
        }
        guard previous == nil || previous?.state != light.state else { return false }
        if light.state == .running, target != .stack, checked.blocked == .databaseUnresponsive {
            // Redmine's DB process observation alone cannot verify schema responsiveness.
            return false
        }
        return light.state == nil || (light.state == .running) != checked.databaseRunning ||
            (light.state == .unresponsive) != (checked.blocked == .databaseUnresponsive)
    }

    private func invalidateDatabaseStatus(_ target: DatabaseAdminTargetIdentity) {
        adminStatuses[target] = nil
        adminConnections[target] = nil
        if dashboardObservesDatabase {
            adminCheckedAt[target] = nil
            if target == databaseAdminSelection, !databaseObservationRetryPending {
                requestDatabaseObservation(showChecking: true)
            }
        }
    }

    var databaseAdminGuidance: (reason: String, next: String)? {
        DatabaseAdminPresentation.guidance(status: databaseAdminStatus)
    }

    func dashboardBecameActive() {
        dashboardObservesDatabase = true
        guard databaseAdminRefresh == nil else { return }
        databaseObservationOnActivation = true
        resumeRequestedDatabaseObservation()
    }

    private func resumeRequestedDatabaseObservation() {
        guard !busy, !databaseAdminWorking, databaseAdminRefresh == nil,
              !databaseObservationRetryPending, databaseObservationAfterOperation || databaseObservationOnActivation else { return }
        let showChecking = databaseObservationAfterOperation
        databaseObservationAfterOperation = false
        databaseObservationOnActivation = false
        requestDatabaseObservation(showChecking: showChecking)
    }

    private func requestDatabaseObservation(showChecking: Bool = false) {
        guard dashboardObservesDatabase, !busy, !databaseAdminWorking,
              databaseAdminSelectionReason == nil, databaseAdminRefresh == nil else { return }
        databaseObservationOnActivation = false
        refreshDatabaseAdmin(target: databaseAdminSelection, automatic: true,
                             showChecking: showChecking || databaseObservationRetryPending)
    }

    private func cancelDatabaseObservation() {
        guard automaticDatabaseCheck else { return }
        databaseAdminRefresh?.cancel()
        databaseAdminRefresh = nil
        automaticDatabaseCheck = false
        databaseObservationRetryPending = false
        databaseAdminChecking = false
    }

    func refreshDatabaseAdmin() {
        guard !databaseAdminInteractionLocked, databaseAdminSelectionReason == nil else { return }
        cancelDatabaseObservation()
        adminMessages[databaseAdminSelection] = nil
        refreshDatabaseAdmin(target: databaseAdminSelection)
    }

    private func refreshDatabaseAdmin(target: DatabaseAdminTargetIdentity, automatic: Bool = false, showChecking: Bool = true) {
        guard quitState == .idle else { return }
        automaticDatabaseCheck = automatic
        databaseObservationShowsChecking = showChecking
        databaseObservationRetryPending = false
        if automatic && showChecking { databaseObservationAfterOperation = false }
        databaseAdminChecking = true
        let read = automatic ? readDatabaseObservation : readDatabaseAdminStatus
        let previous = adminObservations[target]
        let previousWebTarget = databaseAdminInstance
        let started = Date()
        databaseAdminRefresh = Task {
            var superseded = false
            defer {
                if !Task.isCancelled {
                    databaseAdminRefresh = nil
                    databaseAdminChecking = databaseObservationRetryPending
                    automaticDatabaseCheck = databaseObservationRetryPending
                    if superseded { requestDatabaseObservation(showChecking: true) }
                    resumeRequestedDatabaseObservation()
                }
            }
            do {
                let (status, instance) = try await Self.background(stack) {
                    (try read($0, target), $0.databaseAdminRunningTarget())
                }
                guard !Task.isCancelled else { return }
                let databaseChanged = adminObservations[target].map {
                    $0.date >= started && databaseStatusDisagrees(status, target: target, with: $0, after: previous)
                } ?? false
                let webChanged = adminWebObservation.map {
                    $0.date >= started && $0.target != previousWebTarget &&
                        ($0.target != instance || databaseWebStatusDisagrees(status, with: $0.target))
                } ?? false
                if databaseChanged || webChanged {
                    invalidateDatabaseStatus(target)
                    if !dashboardObservesDatabase { adminCheckedAt[target] = Date() }
                    superseded = dashboardObservesDatabase
                    return
                }
                adminObservationErrors[target] = nil
                adminStatuses[target] = status
                adminCheckedAt[target] = Date()
                adminSoftware = status
                databaseAdminInstance = instance
                databaseAdminPHP = status.selectedPHP
                if adminConnections[target] != nil { adminConnections[target] = status.connection }
            } catch is DatabaseObservationBusy where automatic {
                databaseObservationShowsChecking = true
                databaseObservationRetryPending = true
            } catch {
                let detail = await safeError(error)
                let (instance, recorded) = (try? await Self.background(stack) { stack in
                    let recorded = (try? stack.databaseAdminDisplayPreferences().identities.contains(target)) == true
                    return (stack.databaseAdminRunningTarget(), recorded)
                }) ?? (nil, false)
                guard !Task.isCancelled else { return }
                databaseAdminInstance = instance
                if recorded {
                    if accountRecords == nil { accountRecords = [] }
                    accountRecords?.insert(target)
                } else {
                    accountRecords?.remove(target)
                }
                adminStatuses[target] = nil
                adminConnections[target] = nil
                adminCheckedAt[target] = Date()
                if automatic { adminObservationErrors[target] = detail; return }
                adminObservationErrors[target] = nil
                if case .message(let earlier) = adminMessages[target], earlier != detail {
                    adminMessages[target] = .message(earlier + "\n" + detail)
                } else {
                    adminMessages[target] = .init(error: detail)
                }
            }
        }
    }

    func controlDatabaseService(start: Bool) {
        guard (start ? databaseStartBlock : databaseStopBlock) == nil else { return }
        let executable = Self.redmineCLI
        performDatabaseAdminAction { stack, target in
            if start { try stack.startDatabaseService(target: target.id, expectedIdentity: target, executable: executable) }
            else { try stack.stopDatabaseService(target: target.id, expectedIdentity: target) }
            return .databaseChanged
        }
    }

    func openDatabaseAdmin() {
        guard databaseAdminSelectionReason == nil else { return }
        let executable = Self.redmineCLI
        performDatabaseAdminAction { stack, target in
            let result = try stack.openDatabaseAdminResult(target: target.id, expectedIdentity: target, executable: executable)
            return .open(result.url, result.startedDatabase)
        }
    }

    func stopDatabaseAdmin() {
        guard databaseCloseBlock == nil else { return }
        performDatabaseAdminAction { stack, target in
            try stack.stopDatabaseAdmin(expectedIdentity: target)
            return .stopped
        }
    }

    func showDatabaseAdminConnection() {
        guard databaseAdminSelectionReason == nil else { return }
        performDatabaseAdminAction(observeAfter: false) { stack, target in
            .info(try stack.databaseAdminInfo(target: target.id, expectedIdentity: target))
        }
    }

    func selectDatabaseAdminPHP(_ series: String) {
        performDatabaseAdminAction(observeAfter: false) { stack, _ in
            try stack.setDatabaseAdminPHP(series: series)
            return .changedPHP(series)
        }
    }

    func submitDatabaseAdminPassword(_ draft: inout DatabaseAdminPasswordDraft) {
        guard !databaseAdminInteractionLocked, databaseAdminSelectionReason == nil, draft.validationError == nil else { return }
        let password = draft.password
        draft = .init()
        performDatabaseAdminAction(failureGuidance: appText("databaseAdmin.setup-retry")) { stack, target in
            try stack.setDatabaseAdminPassword(target: target.id, password: password, expectedIdentity: target)
            return .passwordSet
        }
    }

    private enum DatabaseAdminAction: Sendable {
        case open(URL, Bool), databaseChanged, info(DatabaseAdminConnection), changedPHP(String), passwordSet, stopped
    }

    private func performDatabaseAdminAction(failureGuidance: String? = nil, observeAfter: Bool = true,
                                            _ action: @escaping @Sendable (LocalStack, DatabaseAdminTargetIdentity) throws -> DatabaseAdminAction) {
        guard !databaseAdminInteractionLocked else { return }
        cancelDatabaseObservation()
        let target = databaseAdminSelection
        databaseAdminWorking = true
        adminMessages[target] = nil
        databaseAdminAction = Task {
            defer {
                databaseAdminWorking = false
                if observeAfter, databaseAdminSelectionReason == nil { refreshDatabaseAdmin(target: target, automatic: true) }
                resumeRequestedDatabaseObservation()
            }
            do {
                let result = try await Self.background(stack) { try action($0, target) }
                guard quitState == .idle else { return }
                switch result {
                case .databaseChanged:
                    adminStatuses[target] = nil
                    adminConnections[target] = nil
                case .open(let url, let started):
                    var notices = started ? [appText("databaseAdmin.auto-started")] : []
                    if !NSWorkspace.shared.open(url) { notices.append(appText("databaseAdmin.browser-failed")) }
                    if !notices.isEmpty { adminMessages[target] = .message(notices.joined(separator: " ")) }
                case .info(let connection):
                    adminConnections[target] = connection
                case .passwordSet:
                    if accountRecords == nil { accountRecords = [] }
                    accountRecords?.insert(target)
                    adminMessages[target] = .message(appText("databaseAdmin.password-saved"))
                case .stopped:
                    databaseAdminInstance = nil
                    adminMessages[target] = .message(appText("databaseAdmin.web-closed"))
                case .changedPHP(let series):
                    databaseAdminPHP = series
                    adminStatuses.removeAll() // Compatibility blocks refer to the previous series.
                    databaseAdminInstance = nil
                }
            } catch {
                let reason = await safeError(error)
                adminStatuses[target] = nil
                adminConnections[target] = nil
                adminCheckedAt[target] = Date()
                adminMessages[target] = .init(error: reason, retry: failureGuidance)
            }
        }
    }

    func exportRedmineDaemon(_ id: String, destination: URL) {
        let executable = Self.redmineCLI
        update(appText("redmine.export-daemon")) { stack, model in
            let export = try await Self.background(stack) {
                let plan = try $0.redmineDaemonPlan(id: id, executable: executable, plistSource: destination)
                try plan.plist.write(to: destination, options: .withoutOverwriting)
                return RedmineDaemonExport(id: id, installation: plan.installationCommands.joined(separator: "\n"),
                                           removal: plan.removalCommands.joined(separator: "\n"))
            }
            model.redmineDaemonExport = export
        }
    }

    static func copyRedmineText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

enum RedmineControl: String {
    case start, stop, restart, register, unregister, recover
    var key: String { "redmine." + rawValue }
}

struct RedmineDaemonExport: Identifiable, Sendable {
    let id: String
    let installation: String
    let removal: String
}
