import Foundation
import LocalWebCore

enum QuitState: Equatable {
    case idle, preparing, saving, failed, confirmingDiscard, waitingToStop, stopping, saveReport, finished

    enum TerminationRequest {
        case begin, waitForReply, terminate
    }

    var terminationRequest: TerminationRequest {
        switch self {
        case .idle: .begin
        case .finished: .terminate
        default: .waitForReply
        }
    }

    var progressLabel: String? {
        switch self {
        case .preparing, .waitingToStop: appText("dashboardModel.preparing-to-quit")
        case .saving: appText("dashboardModel.saving-before-quit")
        case .stopping: appText("dashboardModel.stopping-services")
        default: nil
        }
    }

    mutating func show(_ progress: LocalStack.ShutdownProgress) {
        switch progress {
        case .saving, .redmine: self = .saving
        case .stopping: self = .stopping
        }
    }

    mutating func request() -> Bool {
        guard self == .idle else { return false }
        self = .preparing
        return true
    }

    mutating func fail() { self = .failed }
    mutating func retry() { self = .preparing }
    mutating func confirmDiscard() { self = .confirmingDiscard }
    mutating func discard() { self = .waitingToStop }
    mutating func showingSaveReport() { self = .saveReport }
    mutating func finish() { self = .finished }
    mutating func cancel() { self = .idle }
}

enum ServicePresentation {
    static func label(state: ServiceState?, transition: ServiceState? = nil, failed: Bool = false) -> String {
        (transition ?? state)?.label ?? (failed ? appText("presentation.check-failed") : appText("dashboardView.checking"))
    }

    static func icon(_ state: ServiceState?) -> String {
        switch state {
        case .running: "checkmark.circle.fill"
        case .stopped: "stop.circle"
        case .failed, .unresponsive: "exclamationmark.triangle"
        case .starting, .stopping, nil: "clock"
        }
    }

    static func runningSummary(_ running: [String]?) -> String {
        if let running, !running.isEmpty {
            return appText("dashboardView.running", running.joined(separator: Localization.listSeparator))
        }
        return appText(running == nil ? "dashboardView.checking-running-services" : "dashboardView.no-services-running")
    }
}

enum LaunchPresentation {
    static func redmineIdentity(_ site: DashboardSite) -> DatabaseAdminTargetIdentity? {
        guard site.kind == .redmine, site.redmineUnregistrationStage == nil, let creation = site.redmineCreationID else { return nil }
        return .init(id: "redmine:" + site.id, creationID: creation)
    }

    static func regularStart(mode: StackMode, site: String?, reapplying: Bool) -> String {
        guard mode == .site else { return appText("dashboardView.start-htdocs") }
        guard let site else { return appText("dashboardView.start") }
        return appText(reapplying ? "dashboardView.reapply-site" : "dashboardView.start-site", site)
    }

    struct RedmineAction {
        let label: String
        let target: DatabaseAdminTargetIdentity?
        let enabled: Bool

        init(action: RedmineControl, target: DatabaseAdminTargetIdentity?, name: String?, retrying: Bool, enabled: Bool) {
            self.target = target
            self.enabled = enabled
            if let name, action == .start {
                label = appText("redmine.start-site", name)
            } else if let name, action == .stop {
                label = RedmineServicePresentation.stopLabel(site: name, retrying: retrying)
            } else {
                label = appText(action.key)
            }
        }
    }
}

struct DashboardServiceGroups {
    struct Tile: Identifiable {
        enum ID: Hashable {
            case regular(String)
            case redmine(RedmineLogService)
        }
        let id: ID
        let name: String
        let owner: String
        let state: String
        let icon: String
        let running: Bool
        var version: String? = nil
        var checkedAt: Date? = nil
        var error: String? = nil
        var hasDetails = true
        var sites: [SiteDetail] = []
        var partiallyRunning = false

        var title: String { appText("dashboardView.service-title", name, owner) }
        var accessibilityLabel: String {
            (partiallyRunning ? [title, appText("redmine.services-partially-running"), state] : [title, state])
                .joined(separator: ", ")
        }
    }

    struct SiteDetail: Identifiable {
        let site: DashboardSite
        let component: RedmineServiceTiles.Tile
        let state: String
        let version: String
        let runtime: String?
        let summary: String?
        let error: String?
        var id: String { site.id }
    }

    struct RedmineSite {
        let site: DashboardSite
        let state: RedmineServicePresentation
        let components: RedmineComponents?
        let error: String?
        var canRestore = false

        func details() -> [SiteDetail] {
            let services = RedmineServiceTiles(state: state, registration: site.redmineUnregistrationStage,
                                               components: state == .installRequired ? nil : components)
            return services.tiles.map { tile in
                let puma = tile.service == .puma
                return SiteDetail(site: site, component: tile, state: tile.state.label(canRestore: canRestore),
                                  version: Self.versionLabel(tile.version),
                                  runtime: puma ? appText("redmine.ruby-runtime", Self.versionLabel(tile.ruby)) : nil,
                                  summary: puma ? "Redmine \(site.redmineVersion ?? Self.versionLabel(components?.redmine)) · \(services.heading)" : nil,
                                  error: error)
            }
        }

        static func versionLabel(_ version: RedmineComponentVersion?) -> String {
            guard let version, let number = version.number else { return appText("redmine.version-unknown") }
            switch version.source {
            case .inUse: return appText("redmine.version-in-use", number)
            case .planned: return appText("redmine.version-planned", number)
            case .unknown: return appText("redmine.version-unknown")
            }
        }
    }

    let web: [Tile]
    let database: [Tile]
    let php: [Tile]

    init(statuses: [ServiceStatus], transitions: [String: ServiceState], statusFailed: Bool,
         versions: [String: BinaryVersion], phpVersions: [String: String], expectedPHP: [String], redmine: [RedmineSite]) {
        func regular(_ service: String, name: String, version: String?) -> Tile {
            let status = statuses.first { $0.service == service }
            let transition = transitions[service]
            let state = transition ?? status?.state
            return Tile(id: .regular(service), name: name, owner: appText("dashboardView.services-websites"),
                        state: ServicePresentation.label(state: status?.state, transition: transition, failed: statusFailed),
                        icon: ServicePresentation.icon(state), running: state == .running, version: version,
                        checkedAt: status?.checkedAt, error: status?.error, hasDetails: status != nil || transition != nil)
        }

        let details = Dictionary(grouping: redmine.flatMap { $0.details() }, by: { $0.component.service })
        func dedicated(_ service: RedmineLogService) -> [Tile] {
            guard let sites = details[service], let first = sites.first else { return [] }
            let states = sites.map { $0.component.state }
            let allRunning = states.allSatisfy { $0 == .running }
            let partiallyRunning = !allRunning && states.contains(.running)
            let state = sites.count == 1 ? first.component.state.label : Self.aggregateState(states)
            let icon: String
            if sites.count == 1 {
                icon = first.component.state.icon
            } else if allRunning {
                icon = ServicePresentation.icon(.running)
            } else if partiallyRunning {
                icon = "circle.lefthalf.filled"
            } else {
                icon = ServicePresentation.icon(states.allSatisfy { $0 == .stopped || $0 == .installRequired } ? .stopped : nil)
            }
            return [Tile(id: .redmine(service), name: first.component.name, owner: appText("dashboardView.services-redmine"),
                         state: state, icon: icon, running: allRunning, sites: sites, partiallyRunning: partiallyRunning)]
        }

        web = [regular("apache", name: "Apache", version: versions["apache"]?.label ?? appText("dashboardView.checking"))]
            + dedicated(.httpd) + dedicated(.puma)
        database = [regular("mariadb", name: "MariaDB", version: versions["mariadb"]?.label ?? appText("dashboardView.checking"))]
            + dedicated(.mariadb)
        let services = Set(expectedPHP.map { "php-fpm-" + $0 } + statuses.map(\.service).filter { $0.hasPrefix("php-fpm-") })
        php = services.sorted { $0.compare($1, options: .numeric) == .orderedAscending }.map { service in
            let series = String(service.dropFirst("php-fpm-".count))
            return regular(service, name: "PHP-FPM " + series, version: phpVersions[series])
        }
    }

    private static func aggregateState(_ states: [RedmineServicePresentation]) -> String {
        let running = states.count { $0 == .running }
        let stopped = states.count { $0 == .stopped }
        let missing = states.count { $0 == .installRequired }
        let unverified = states.count - running - stopped - missing
        var parts = [appText("redmine.services-running", String(running), String(states.count))]
        if stopped > 0 { parts.append(appText("redmine.services-stopped-count", String(stopped))) }
        if missing > 0 { parts.append(appText("redmine.services-missing-count", String(missing))) }
        if unverified > 0 { parts.append(appText("redmine.services-unverified-count", String(unverified))) }
        return parts.joined(separator: " · ")
    }
}

enum SitePresentation {
    static func publication(published: Bool, apache: ServiceState?, error: String?) -> String {
        if error != nil { return appText("presentation.needs-review") }
        guard published else { return appText("presentation.stopped") }
        switch apache {
        case .running: return appText("presentation.published")
        case .stopped, nil: return appText("presentation.stopped")
        default: return appText("presentation.needs-review")
        }
    }

    static func generationLabels(usesDatabase: Bool, saving: Bool, failed: Bool,
                                 unsaved: Bool, saved: Bool, pending: Bool,
                                 newer: Bool, branched: Bool, hasIssues: Bool, adoptedBranch: Bool = false) -> [String] {
        guard usesDatabase else { return ["—"] }
        if saving { return [appText("presentation.saving")] }
        var labels: [String] = []
        if failed { labels.append(appText("presentation.save-failed")) }
        if unsaved || failed { labels.append(appText("presentation.unsaved")) }
        if pending || hasIssues { labels.append(appText("presentation.review-incomplete-generations-or-history")) }
        if adoptedBranch { labels.append(appText("presentation.adopted-branch")) }
        if branched { labels.append(appText("presentation.branched-history")) }
        if newer { labels.append(appText("presentation.newer-generation-available")) }
        if labels.isEmpty { labels.append(saved ? appText("presentation.saved") : appText("presentation.no-generations")) }
        return labels
    }
}

struct RedmineBackupActivity {
    let history: RedmineRunHistory?
    let pendingCount: Int
    let next: RedmineNextBackup
    let times: DashboardModel.RedmineBackupTimes?

    var lastAttempt: Date? { history?.lastAttemptAt }
    var lastLocal: Date? { history?.lastLocalAt }
    var lastPublished: Date? { history?.lastPublishedAt }

    func firstLabel(local: Date?) -> String? {
        guard let since = times?.firstSince, pendingCount == 0,
              max(lastLocal ?? .distantPast, local ?? .distantPast) <= since else { return nil }
        switch next {
        case .scheduled(let date), .waiting(.grace, let date?):
            return appText("redmine.first-backup", RedmineNextBackup.scheduled(date).label)
        default: return nil
        }
    }
}

enum RedmineNextBackup: Equatable {
    enum Reason: String, CaseIterable {
        case stopped, database, trial, disabled, grace, busy, retry, scheduleError, stateError, future, unavailable
    }
    case scheduled(Date)
    case waiting(Reason, Date? = nil)

    static func resolve(service: RedmineServicePresentation, trial: Bool = false, enabled: Bool = true,
                        invalidSchedule: Bool = false, invalidState: Bool = false, future: Bool = false,
                        grace: Bool = false, busy: Bool = false, retry: Bool = false, next: Date? = nil,
                        now: Date = Date()) -> Self {
        if trial { return .waiting(.trial) }
        if invalidSchedule { return .waiting(.scheduleError) }
        if !enabled { return .waiting(.disabled) }
        if invalidState { return .waiting(.stateError) }
        if future { return .waiting(.future, next) }
        switch service {
        case .databaseOnly: return .waiting(.database)
        case .stopped, .startupFailed: return .waiting(.stopped)
        case .running: break
        case .starting, .stopping, .scopePending:
            guard let next else { return .waiting(.unavailable) }
            if next <= now { return .waiting(.busy) }
        default: return .waiting(.unavailable)
        }
        if busy, let next, next <= now { return .waiting(.busy) }
        if grace { return .waiting(.grace, next) }
        if retry { return .waiting(.retry, next) }
        return next.map(Self.scheduled) ?? .waiting(.unavailable)
    }

    var label: String {
        func format(_ date: Date) -> String {
            RedmineCalendarRule.label(for: date, zone: .current, language: Localization.language)
        }
        switch self {
        case .scheduled(let date):
            return format(date)
        case .waiting(let reason, let date):
            let message = appText("redmine.run.next." + reason.rawValue)
            return [message, date.map(format)].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

enum RedmineRunPresentation {
    static func cause(_ code: RedmineBackupCause, measurement: RedmineArchiveMeasurement?) -> String {
        guard code == .size || code == .count else { return Localization.text(code.rawValue, arguments: []) }
        guard let measurement else { return appText(code == .size ? "progress.size" : "progress.count") }
        let values = [measurement.actual, measurement.limit]
        let numbers = values.map { $0.formatted(.number.locale(AppLocalization.locale)) }
        if code == .count { return Localization.text(code.rawValue, arguments: numbers) }
        var sizes = values.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .binary) }
        // An archive can exceed the limit by one byte. Do not round that difference away.
        if sizes[0] == sizes[1] {
            sizes = zip(sizes, numbers).map { "\($0) (\($1) B)" }
        }
        return Localization.text(code.rawValue, arguments: sizes)
    }

    static func date(_ date: Date?) -> String {
        date?.formatted(.dateTime.year().month().day().hour().minute().second().locale(AppLocalization.locale))
            ?? appText("redmine.none-yet")
    }

    static func guidance(_ stage: RedmineRun.Stage?, cause: RedmineBackupCause? = nil,
                         recoveryFailed: Bool = false) -> String {
        let action: String
        if let cause, cause != .unknown {
            action = appText("progress.next." + cause.rawValue)
        } else if let stage {
            action = appText("redmine.run.stage." + stage.rawValue)
        } else {
            action = appText("progress.retrySave")
        }
        return recoveryFailed ? appText("progress.restart") + "\n" + action : action
    }

    static func guidance(_ failure: RedmineRunHistory.PeriodicFailure) -> String {
        guidance(failure.stage, cause: failure.cause, recoveryFailed: failure.recoveryFailed)
    }

    static func guidance(for run: RedmineRun) -> String? {
        let failed = run.result != .success && run.result != .skippedEquivalent
        guard failed || run.cleanupCause != nil else {
            return run.recovery == .failed ? appText("progress.restart") : nil
        }
        return guidance(run.failureStage, cause: failed ? run.causeCode : run.cleanupCause,
                        recoveryFailed: run.recovery == .failed)
    }

    static func heading(_ run: RedmineRun) -> String {
        let trigger = appText("redmine.periodic-kind." + run.trigger.rawValue)
        let duration = appText("redmine.run.seconds", run.duration.formatted(
            .number.precision(.fractionLength(1)).locale(AppLocalization.locale)))
        let retry = run.retry > 0 ? appText("redmine.run.retry", String(run.retry)) : nil
        return [trigger, retry, date(run.startedAt), duration, appText("redmine.run.result." + run.result.rawValue)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func detail(_ run: RedmineRun, mac: String?) -> String {
        let id = run.generationID.map { String($0.uuidString.prefix(8)) } ?? "—"
        let bytes = run.bytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) }
        let kind = run.reused.map { appText($0 ? "redmine.run.reused" : "redmine.run.new") }
        let source = mac.map(restoreDisplayText) ?? appText("redmine.periodic-kind.unknown")
        let check = run.rechecked == true ? appText("redmine.run.rechecked") : nil
        return [id, appText("redmine.run.mac", source), bytes ?? "—", kind ?? "—", check]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

enum RedmineServicePresentation {
    case checking, unavailable, installRequired, installing, installFailed, starting, stopping
    case pausedForSave, resuming, resumeFailed, retryingStartup
    case running, unresponsive, startupFailed, stopped, recoveryRequired, databaseOnly, stopFailed, scopePending

    static func stopLabel(site: String, retrying: Bool) -> String {
        appText(retrying ? "redmine.retry-stop-site" : "redmine.stop-site", site)
    }

    init(runtime: RedmineDashboardRuntime) {
        if runtime.recoveryRequired { self = .recoveryRequired }
        else if runtime.startupRetrying { self = .retryingStartup }
        else if runtime.stopFailed { self = .stopFailed }
        else if runtime.scopeOperationState == "unconfirmed" || runtime.closureUnverified { self = .unavailable }
        else if runtime.scopeOperationState != nil { self = .scopePending }
        else if runtime.startupFailure != nil { self = .startupFailed }
        else if !runtime.installed { self = .installRequired }
        else if runtime.scope == .db { self = runtime.responding ? .unavailable : .databaseOnly }
        else if runtime.responding { self = .running }
        else if runtime.supervisorRunning, let components = runtime.components,
                [components.apache, components.puma, components.mariaDB].contains(where: { $0.state == .starting }) {
            self = .starting
        }
        else if runtime.hasLiveProcesses || runtime.agentLoaded { self = .unresponsive }
        else { self = .stopped }
    }

    init(component: RedmineComponent?, fallback: Self) {
        self = switch component?.state {
        case .running: .running
        case .starting: .starting
        case .stopped: .stopped
        case .unverified: .unavailable
        case nil: fallback
        }
    }

    var label: String {
        switch self {
        case .retryingStartup: appText("redmine.startup-retrying")
        case .pausedForSave: appText("progress.paused")
        case .resuming: appText("progress.resuming")
        case .resumeFailed: appText("progress.resumeFailed")
        case .databaseOnly: appText("redmine.db-only")
        case .stopFailed: appText("redmine.stop-failed")
        case .scopePending: appText("redmine.scope-pending")
        case .checking: appText("redmine.checking")
        case .unavailable: appText("redmine.state-unverified")
        case .installRequired: appText("redmine.not-installed-here")
        case .installing: appText("redmine.install-progress")
        case .installFailed: appText("redmine.install-failed-status")
        case .starting: ServiceState.starting.label
        case .stopping: ServiceState.stopping.label
        case .running: appText("redmine.running")
        case .unresponsive: appText("redmine.starting-or-unresponsive")
        case .startupFailed: appText("redmine.startup-failure-title")
        case .stopped: appText("redmine.stopped")
        case .recoveryRequired: appText("redmine.recovery-required")
        }
    }

    func label(canRestore: Bool) -> String {
        self == .installRequired && canRestore ? label + " · " + appText("redmine.shared-restore-available") : label
    }

    var icon: String {
        switch self {
        case .running: ServicePresentation.icon(.running)
        case .databaseOnly, .stopped, .installRequired: ServicePresentation.icon(.stopped)
        case .resumeFailed, .stopFailed, .unavailable, .installFailed, .unresponsive, .startupFailed, .recoveryRequired:
            ServicePresentation.icon(.failed)
        case .pausedForSave, .resuming, .retryingStartup, .scopePending, .checking, .installing, .starting, .stopping: ServicePresentation.icon(nil)
        }
    }

}

struct RedmineServiceObservation: Equatable {
    let state: RedmineServicePresentation
    let mariaDBState: RedmineServicePresentation
    let components: RedmineComponents?
    let error: String?
    let installed: Bool
    let supervisorRunning: Bool
    private let hasLiveServices: Bool
    let sitePublished: Bool

    init(runtime: RedmineDashboardRuntime) {
        state = RedmineServicePresentation(runtime: runtime)
        mariaDBState = runtime.mariaDBRunning ? .running : .stopped
        components = runtime.components
        error = runtime.startupFailure.map(Self.withServiceGuidance)
            ?? (runtime.scopeOperationState == "unconfirmed" || runtime.closureUnverified ? appText("redmine.outcome-unknown") : nil)
        installed = runtime.installed
        supervisorRunning = runtime.supervisorRunning
        hasLiveServices = runtime.hasLiveProcesses || runtime.agentLoaded
        sitePublished = runtime.responding && runtime.scope != .db
    }

    init(error: String, components: RedmineComponents? = nil) {
        state = .unavailable
        mariaDBState = components?.mariaDB.state == .running ? .running : .unavailable
        self.components = components
        self.error = error
        installed = false
        supervisorRunning = false
        hasLiveServices = false
        sitePublished = false
    }

    func permits(_ action: RedmineControl, busy: Bool, unregistering: Bool) -> Bool {
        guard !busy, !unregistering, state != .recoveryRequired, state != .unavailable, state != .scopePending else { return false }
        switch action {
        case .start: return installed && !sitePublished && (!hasLiveServices || state == .databaseOnly)
        case .stop: return hasLiveServices && state != .databaseOnly
        case .restart: return state != .retryingStartup && installed && hasLiveServices && state != .databaseOnly && state != .stopFailed
        default: return false
        }
    }

    static func withServiceGuidance(_ reason: String) -> String {
        // Core diagnostics and persisted startup failures can already direct users to this menu.
        if reason.localizedCaseInsensitiveContains(appText("redmine.logs")) { return reason }
        // This diagnostic also appears inside parentheses in saved errors. Punctuate it only here.
        if Localization.language == "ja", reason.hasSuffix(Localization.text("model.creation-id-does-not-match-or-origin", arguments: [])) {
            return appText("redmine.state-check-guidance", reason + "。")
        }
        return appText("redmine.state-check-guidance", reason)
    }

    static func summary(_ states: [RedmineServicePresentation?]) -> String {
        let running = states.count { $0 == .running }
        let failures = states.count { $0 == .startupFailed }
        let unverified = states.count { $0 == .unavailable }
        var parts = [appText("redmine.services-running", String(running), String(states.count))]
        if failures > 0 {
            parts.append(appText(failures == 1 ? "redmine.services-failed-one" : "redmine.services-failed", String(failures)))
        }
        if unverified > 0 {
            parts.append(appText(unverified == 1 ? "redmine.services-unverified-one" : "redmine.services-unverified", String(unverified)))
        }
        return parts.joined(separator: " · ")
    }
}


struct RedmineServiceTiles {
    struct Tile: Identifiable {
        let service: RedmineLogService
        let name: String
        let state: RedmineServicePresentation
        let version: RedmineComponentVersion?
        var ruby: RedmineComponentVersion?
        var id: RedmineLogService { service }
    }

    let heading: String
    let tiles: [Tile]

    init(state: RedmineServicePresentation, registration: RedmineUnregistrationStage?, components: RedmineComponents?) {
        heading = registration.map(RedmineRegistrationPresentation.label) ?? state.label
        let fallback: RedmineServicePresentation = switch state {
        case .unavailable, .installRequired, .installing, .installFailed, .starting, .stopping: state
        default: .checking
        }
        func tile(_ service: RedmineLogService, _ name: String, _ component: RedmineComponent?) -> Tile {
            let serviceState: RedmineServicePresentation
            if registration != nil { serviceState = .unavailable }
            else if service == .puma && [.pausedForSave, .resuming, .resumeFailed].contains(state) { serviceState = state }
            else { serviceState = .init(component: component, fallback: fallback) }
            return Tile(service: service, name: name, state: serviceState, version: component?.version)
        }
        var puma = tile(.puma, "Puma", components?.puma)
        puma.ruby = components?.ruby
        tiles = [tile(.httpd, "Apache", components?.apache), puma,
                 tile(.mariadb, "MariaDB", components?.mariaDB)]
    }
}

// Only the dashboard abbreviates paths. Keep the original URLs for Finder.
func restoreDisplayText(_ text: String) -> String {
    text.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        .replacingOccurrences(of: #"/Users[/](?!Shared(?:/|$))[^/\s"'<>]+"#, with: "~", options: .regularExpression)
}

struct RestoreProgress {
    enum Operation: Equatable {
        case restore, save(RedmineRun.Trigger), verify, hyperV(checkOnly: Bool)

        var initialSteps: [RestoreStep] {
            switch self {
            case .restore: RestoreStep.candidate
            case .save: [.saveCheck]
            case .verify: RestoreStep.verification
            case .hyperV(let checkOnly): checkOnly ? [.inspectFolder] : RestoreStep.hyperV
            }
        }
    }

    let operation: Operation
    var creationID: UUID?
    private(set) var run: RedmineRun?
    private(set) var sourceFolder: String?
    private var failureCode: RedmineBackupCause?
    private var measurement: RedmineArchiveMeasurement?
    private(set) var failureDetail: String?
    var importState: RedmineImportDisposition?
    var failedCheck: String?
    var serviceReconfirmed = false

    var needsAttention: Bool { failure != nil || run?.recovery == .failed || run?.cleanupCause != nil }

    var saveService: RedmineServicePresentation? {
        guard case .save = operation else { return nil }
        if run?.recovery == .failed && !serviceReconfirmed { return .resumeFailed }
        guard end == nil else { return nil }
        if current == .resumeRedmine && run?.recovery != .confirmed { return .resuming }
        if current == .pauseRedmine { return .checking }
        if detail == .paused || (current == .collectFiles && timings[.pauseRedmine] != nil) { return .pausedForSave }
        return nil
    }

    var cleanupLabel: String? {
        run?.cleanupCause.map { RedmineRunPresentation.cause($0, measurement: run?.cleanupMeasurement) }
    }

    var causeLabel: String {
        if failure == nil, let cleanupLabel { return cleanupLabel }
        if failure == nil, run?.recovery == .failed {
            return appText(succeeded ? "progress.savedRecoveryFailed" : "progress.savingRecoveryFailed")
        }
        if let code = failureCode ?? run?.causeCode, code != .unknown {
            return RedmineRunPresentation.cause(code, measurement: measurement ?? run?.measurement)
        }
        if let cause = run?.cause, cause != .other { return appText("redmine.run.cause." + cause.rawValue) }
        if let failedCheck {
            return failureDetail ?? appText("progress.checkFailed", appText("redmine.import.check." + failedCheck))
        }
        if let cause, cause != .other { return appText("restore.cause." + cause.rawValue) }
        return failureDetail ?? Localization.text(RedmineBackupCause.unknown.rawValue, arguments: [])
    }

    var recoveryLabel: String {
        switch run?.recovery {
        case .confirmed: appText("progress.confirmed")
        case .notNeeded: appText(timings[.pauseRedmine] == nil ? "progress.notNeeded" : "redmine.state-unverified")
        case .failed where run?.recoveryCause == .unknown: appText("redmine.state-unverified")
        case .failed: Localization.text((run?.recoveryCause ?? .unknown).rawValue, arguments: [])
        case nil: appText("redmine.state-unverified")
        }
    }

    var nextAction: String {
        if failure == nil, run?.recovery == .failed, run?.cleanupCause == nil { return appText("progress.restart") }
        let code = failure == nil ? run?.cleanupCause : failureCode ?? run?.causeCode
        return RedmineRunPresentation.guidance(run?.failureStage, cause: code, recoveryFailed: run?.recovery == .failed)
    }

    // The trace can have ended before the worker returns its redacted diagnostic.
    mutating func recordFailure(_ error: Error? = nil, redacted: String?) {
        let text = redacted?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let text, !text.isEmpty { failureDetail = restoreDisplayText(text) }
        if let error, run?.causeCode == nil || run?.causeCode == .unknown {
            failureCode = .classify(error)
            measurement = .from(error)
        }
        guard end == nil else { return }
        receive(.init(id, current, .failed(.unknown, error.map(RestoreCause.init) ?? .other)))
    }

    enum Recovery: Equatable {
        case returned
        case failed(RestoreCause)

        func summary(required: Bool?) -> String {
            switch self {
            case .failed(let cause):
                return appText("restore.recoveryFailed", appText("restore.cause." + cause.rawValue))
            case .returned:
                guard let required else { return appText("restore.recoveryUnverified") }
                return appText(required ? "restore.outcome.recoveryNeeded" : "restore.recovered")
            }
        }
    }

    struct Timing {
        let start: Date
        var finish: Date?
    }
    enum State: String { case pending, running, done, failed }

    let id: UUID
    let site: String
    let importing: Bool
    let start: Date
    private(set) var plan: [RestoreStep]?
    private(set) var steps: [RestoreStep] = RestoreStep.candidate
    private(set) var timings: [RestoreStep: Timing] = [:]
    private(set) var current: RestoreStep = .prepare
    private(set) var detail: RestoreDetail?
    private(set) var amount: RestoreEvent.Amount?
    private(set) var end: Date?
    private(set) var failure: RestoreOutcome?
    private(set) var cause: RestoreCause?
    var recovery: Recovery?
    var importCreationID: UUID?
    var backup: RedmineGeneration?
    var warnings: [String] = []

    init(site: String, importing: Bool, id: UUID = UUID(), start: Date = Date(),
         operation: Operation = .restore, creationID: UUID? = nil) {
        self.operation = operation
        self.creationID = creationID
        steps = operation.initialSteps
        if operation != .restore, let first = steps.first {
            current = first
            timings[first] = Timing(start: start)
        }
        self.site = site
        self.importing = importing
        self.id = id
        self.start = start
    }

    func matches(_ candidate: DashboardSite) -> Bool {
        candidate.kind == .redmine && candidate.id == site &&
            (!importing || (importCreationID != nil && candidate.redmineCreationID == importCreationID))
    }

    mutating func receive(_ event: RestoreEvent) {
        guard event.operationID == id, end == nil else { return }
        if let run = event.run { self.run = run }
        if let source = event.sourceFolder { sourceFolder = source }
        if let plan = event.plan {
            self.plan = plan
            steps = plan
        }
        let step = event.step
        switch event.phase {
        case .started:
            if !steps.contains(step) { steps.append(step) }
            current = step
            timings[step] = Timing(start: event.time)
            detail = event.detail
            amount = nil
        case .updated:
            guard current == step else { return }
            detail = event.detail
            amount = event.amount
        case .skipped:
            steps.removeAll { $0 == step }
            plan?.removeAll { $0 == step }
            timings[step] = nil
        case .completed:
            timings[step]?.finish = event.time
        case .failed(let outcome, let reason):
            current = step
            if timings[step]?.finish == nil { timings[step]?.finish = event.time }
            detail = event.detail
            failure = outcome
            cause = reason
            end = event.time
        }
    }

    // The worker can still throw after the last boundary (for example during cleanup).
    mutating func succeed(at time: Date = Date()) {
        guard end == nil else { return }
        end = time
    }

    var succeeded: Bool { end != nil && failure == nil }
    var number: Int { (steps.firstIndex(of: current) ?? 0) + 1 }
    var fraction: Double {
        if succeeded { return 1 }
        guard let plan, !plan.isEmpty else { return 0 }
        let completed = plan.filter { state($0) == .done }.count
        return Double(min(completed, plan.count - 1)) / Double(plan.count)
    }

    func state(_ step: RestoreStep) -> State {
        if current == step && failure != nil { return .failed }
        if step == .resumeRedmine && run?.recovery == .failed { return .failed }
        guard let timing = timings[step] else { return .pending }
        return timing.finish == nil ? .running : .done
    }

    static func elapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        let minutes = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        return seconds < 3600 ? minutes : "\(seconds / 3600):\(minutes)"
    }

    func records(in home: URL) -> [URL] {
        guard site.range(of: #"^[a-z][a-z0-9_-]{0,31}\z"#, options: .regularExpression) != nil else { return [] }
        switch operation {
        case .save:
            let root = home.appending(path: "redmine").appending(path: site)
            return [root.appending(path: "logs/operations.log"), root.appending(path: "state/backup-runs.json")]
        case .hyperV(false) where succeeded || importState == .retry || importState == .partial || importState == .registered:
            return [home.appending(path: "redmine-import").appending(path: site).appending(path: "import.json")]
        default: return []
        }
    }

    var errorSummary: String? {
        guard operation == .restore, let cause else { return nil }
        let reason = appText("restore.cause." + cause.rawValue)
        if detail == .commit { return appText("restore.detail.commit") + Localization.listSeparator + reason }
        return reason
    }

    var backupLabel: String? {
        guard let backup else { return nil }
        var parts = [AppLocalization.date(backup.createdAt), String(backup.id.uuidString.prefix(8))]
        if let mac = backup.sourceMac, mac.utf8.count <= 255,
           mac.range(of: #"^[\p{L}\p{M}\p{N} ._’'()-]+\z"#, options: .regularExpression) != nil {
            parts.append(mac)
        }
        return parts.joined(separator: " · ")
    }
}
