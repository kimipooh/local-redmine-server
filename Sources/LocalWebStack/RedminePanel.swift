import AppKit
import LocalWebCore
import SwiftUI
import UniformTypeIdentifiers

struct RedmineLANInput: Equatable, Sendable {
    var address = ""
    var port = ""
    var allowlist = ""

    init(lan: RedmineLAN? = nil) {
        if let lan {
            address = lan.address
            port = String(lan.port)
            allowlist = lan.allowed.joined(separator: ", ")
        }
    }

    var isEmpty: Bool { address.isEmpty && port.isEmpty && allowlist.isEmpty }

    func configuration() throws -> RedmineLAN {
        let portText = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(portText), String(port) == portText else { throw InvalidPort() }
        return try RedmineLAN(address: address.trimmingCharacters(in: .whitespacesAndNewlines), port: port,
                              allowed: allowlist.split(whereSeparator: { $0 == "," || $0.isNewline })
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    private struct InvalidPort: LocalizedError {
        var errorDescription: String? { appText("redmine.invalid-port") }
    }
}

struct RedmineAutomaticLANPresentation {
    let interfaceLabel: String
    let address: String
    let cidr: String
    let portText: String
    let url: URL?

    init(network: RedmineLANNetwork, settings: RedmineLANSettings) throws {
        let candidate = try network.select(settings.interface)
        interfaceLabel = candidate.label
        address = candidate.address
        // Selection only returns usable candidates, which always have a CIDR.
        cidr = candidate.cidr ?? ""
        if let port = settings.automaticPort {
            portText = String(port)
            url = try RedmineLAN(address: address, port: port, allowed: [cidr]).url
        } else {
            portText = appText("redmine.lan-port-assigned-on-save")
            url = nil
        }
    }
}

enum RedmineRegistrationPresentation {
    static func label(_ stage: RedmineUnregistrationStage) -> String {
        let summary = appText(key(stage))
        return stage == .unregistered ? summary : summary + " · " + appText("redmine.unregister-stage." + stage.rawValue)
    }

    static func key(_ stage: RedmineUnregistrationStage?) -> String {
        switch stage {
        case nil: "redmine.name"
        case .unregistered: "redmine.unregister-complete"
        default: "redmine.unregister-in-progress"
        }
    }
}

struct RedmineAvailability {
    let installed: Bool
    let running: Bool
    let responding: Bool
    let recovery: Bool
    let busy: Bool
    let passwordVerified: Bool
    var databaseOnly = false
    var importedFromBackup = false
    var unregistration: RedmineUnregistrationStage? = nil

    var canStart: Bool { canManage && (!running || databaseOnly) }
    var canStop: Bool { unregistration == nil && running && !databaseOnly && !recovery && !busy }
    var canRegisterAgent: Bool { canManage && !running }
    var canManage: Bool { unregistration == nil && installed && !recovery && !busy }
    var canOpen: Bool { canManage && responding }
    var canEditLAN: Bool { canManage }
    var showsPasswordVerified: Bool { !importedFromBackup && passwordVerified }
    var canVerifyLAN: Bool { canEditLAN && (!running || responding) && !importedFromBackup }
    func passwordURL(_ localURL: URL?) -> URL? {
        canOpen ? localURL?.appending(path: "my/password") : nil
    }

    func canDisableLAN(_ saved: RedmineLANSettings?) -> Bool {
        canEditLAN && saved?.enabled == true
    }

    func showsLANPreview(settings: RedmineLANSettings, input: RedmineLANInput, saved: RedmineLANSettings?) -> Bool {
        // Saved values already appear under "current" or "next start"; preview only unsaved edits
        // and what an automatic setting would publish once enabled.
        let saved = saved ?? .init()
        return settings != saved
            || (settings.mode == .manual && input != RedmineLANInput(lan: saved.manual))
            || (settings.mode == .automatic && !settings.enabled)
    }
}

struct RedmineStateLine: View {
    let site: DashboardSite
    @ObservedObject var model: DashboardModel

    var body: some View {
        WrappingRow(spacing: 12) {
            state(appText("dashboardView.services-web"), model.redmineServiceState(site))
            state(appText("redmine.db-status-short"), model.redmineMariaDBState(site))
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private func state(_ name: String, _ state: RedmineServicePresentation) -> some View {
        HStack(spacing: 4) {
            Text(name)
            Circle().fill(state == .running ? Color.green : Color.secondary)
                .frame(width: 7, height: 7).accessibilityHidden(true)
            Text(state.label(canRestore: model.hasRedmineBackup(site)))
        }
    }
}

struct RedminePanel: View {
    let site: DashboardSite
    @ObservedObject var model: DashboardModel
    @State var status: RedmineStatus?
    @State private var statusError: String?
    @State private var checkingUpdates = false
    @State private var loadingTrialBackups = false
    @State private var trialBackups: RedmineTrialSelection?
    @State private var trialGeneration: UUID?
    @State private var trialKey: URL?
    @State private var removingTrial = false
    @State private var updateResult: RedmineUpdateCheck?
    @State private var updateError: String?
    @State private var lanInput = RedmineLANInput()
    @State private var lanSettings = RedmineLANSettings()
    @State private var lanNetwork: RedmineLANNetwork?
    @State private var lanNetworkError: String?
    @State private var lanDetails = false
    @State private var confirmingEmptyInstall = false
    @State private var showingVerification = false
    @State private var pendingRestore: RedmineGeneration?
    @State private var cipherKey: URL?
    @State private var confirmRestoreWithoutKey = false
    @State private var retryLocale: String?
    @State private var unregistrationPlan: RedmineUnregistrationPlan?
    @State private var planError: String?

    private var progress: RedmineInstallationProgress? { model.redmineInstallations[site.id] }

    private var isUninstalled: Bool {
        site.redmineTrial == nil && model.redmineServiceState(site) == .installRequired && site.redmineUnregistrationStage == nil
    }

    var body: some View {
        let save = model.saveProgress(site)
        VStack(alignment: .leading, spacing: 0) {
            if site.registrationMismatch && model.configuration?.dataFolder != .mismatch {
                Label(appText("folder.mismatch"), systemImage: "exclamationmark.triangle").padding()
            }
            if model.configuration?.dataFolder.hasRegistry == false && model.stack.redmineOnly {
                localBackups
            } else {
                siteDetails
            }
        }
        .opacity(save == nil ? 1 : 0).allowsHitTesting(save == nil).accessibilityHidden(save != nil)
        .overlay {
            if let save {
                RestoreProgressView(progress: save, service: model.redmineStatusLabel(site),
                                    locations: save.records(in: model.stack.home), close: { model.dismissSave(save) })
                    .id(save.id).padding(14)
            }
        }
        .task(id: StatusRequest(busy: model.busy, revision: model.configurationRevision)) {
            guard !model.busy else { return }
            var previous: RedmineStatus?
            while !Task.isCancelled {
                if !showingVerification { previous = await refreshStatus(previous: previous) ?? previous }
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
            }
        }
        .sheet(isPresented: $showingVerification, onDismiss: model.clearVerification) {
            if let creationID = site.redmineCreationID {
                GenerationVerificationSheet(model: model, site: site.id, creationID: creationID,
                                            known: knownCopies, cleanup: cleanupLabels, close: { showingVerification = false })
            }
        }
        .sheet(item: $pendingRestore, onDismiss: { cipherKey = nil }) { generation in
            restoreConfirmation(generation)
        }
    }

    @ViewBuilder private var temporaryDataSection: some View {
        if let items = status?.temporaryData, !items.isEmpty {
            DisclosureGroup(appText("redmine.temporary-data") + " (\(items.count))") {
                ForEach(items, id: \.path) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.path).textSelection(.enabled)
                        if let bytes = item.logicalBytes { Text(bytes.formatted(.byteCount(style: .file))) }
                        Text(item.message + " " + item.nextAction)
                        Button(appText("restore.showInFinder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                        }
                    }.font(.callout)
                }
            }
        }
    }

    private var localBackups: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(site.name).font(.title2.bold()).lineLimit(1)
            RedmineStateLine(site: site, model: model)
            if let status {
                let canRestore = model.canRestoreGeneration(site, status: status)
                if status.restoreRecoveryRequired {
                    Label(appText("redmine.recovery-required"), systemImage: "exclamationmark.triangle")
                    control(.recover, enabled: !model.busy && model.configuration?.dataFolder.allowsLocalRestore == true)
                }
                Text(appText("redmine.generations")).font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        temporaryDataSection
                        let local = status.localVerifiedGenerations ?? []
                        if let published = status.lastPublishedAt {
                            LabeledContent(appText("redmine.last-publish"), value: date(published))
                        }
                        if local.isEmpty {
                            Text(appText(status.lastPublishedAt == nil ? "folder.empty" : "folder.receipt"))
                        }
                        if !local.isEmpty && !canRestore && !model.busy && model.configuration?.dataFolder.allowsLocalRestore == true {
                            Text(appText("folder.stop"))
                        }
                        ForEach(local.sorted { $0.createdAt > $1.createdAt }) { generation in
                            let pending = status.pendingGenerations.contains { $0.id == generation.id }
                            HStack {
                                generationRow(generation, state: pending ? "folder.pending" : "folder.retained")
                                Spacer()
                                Button(appText("redmine.restore")) { pendingRestore = generation }.disabled(!canRestore)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let statusError {
                ScrollView { Text(statusError).textSelection(.enabled) }
            } else { ProgressView() }
            verifyButton
            RedmineServiceControls(site: site, model: model)
        }.padding(14)
    }

    private var siteDetails: some View {
        VStack(alignment: .leading, spacing: 0) {
            if status?.restoreRecoveryRequired == true {
                HStack {
                    Text(appText("redmine.recovery-required")).font(.callout)
                    control(.recover, enabled: !model.busy)
                }.padding(10)
            }
            siteScroll
        }
    }

    private var siteScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(site.name).font(.title2.bold())
                if let times = model.redmineBackupTimes[site.id], times.creationID == site.redmineCreationID,
                   let retry = times.retryLabel, model.saveProgress(site)?.end != nil || model.saveProgress(site) == nil {
                    Label(retry, systemImage: "clock.arrow.circlepath").foregroundStyle(.orange)
                }
                if let history = status?.backupRuns, history.previousSaveInterrupted,
                          let run = history.runs.first(where: { $0.trigger != .publish && $0.result != .skippedEquivalent }),
                          run.causeCode != .cancelled {
                    Label(appText("progress.interrupted"), systemImage: "exclamationmark.triangle.fill")
                        .font(.headline).foregroundStyle(.orange)
                    Text(RedmineRunPresentation.guidance(nil, cause: run.causeCode, recoveryFailed: run.recovery == .failed))
                }
                if model.stack.redmineOnly && model.saveProgress(site) == nil {
                    RedmineStateLine(site: site, model: model)
                    if let components = model.redmineComponents(site) ?? status?.components {
                        componentVersions(components)
                    }
                }
                temporaryDataSection
                if isUninstalled {
                    Text(model.redmineStatusLabel(site)).font(.callout)
                    handoffRestore
                    verifyButton
                    if canEditInitialLocale { initialLocaleField }
                    Button(appText("redmine.install-empty")) { confirmingEmptyInstall = true }.disabled(model.busy)
                }
                if let progress, status?.unregistration == nil { installation(progress) }
                if site.redmineTrial == nil, !isUninstalled, site.redmineUnregistrationStage == nil, status?.unregistration == nil,
                   status?.installed ?? model.redmineIsInstalled(site) {
                    updateCheck
                }
                if let trial = status?.trial ?? site.redmineTrial {
                    trialDetails(trial)
                    LabeledContent(appText("redmine.periodic-next"), value: RedmineNextBackup.waiting(.trial).label)
                    RedmineServiceControls(site: site, model: model)
                    Button(appText("redmine.trial.remove"), role: .destructive) { removingTrial = true }
                        .disabled(model.busy)
                } else if let status {
                    if !isUninstalled {
                        overview(status)
                        if !model.stack.redmineOnly { registration(status) }
                        if status.unregistration == nil && !status.installed && progress == nil && !status.restoreRecoveryRequired,
                           status.installationStage != nil {
                            if canEditInitialLocale { initialLocaleField }
                            Button(appText("redmine.retry")) { model.retryRedmineInstallation(site.id, locale: localeForRetry) }
                                .disabled(model.busy)
                        }
                    }
                    if !isUninstalled { generations(status) }
                    if status.unregistration == nil && status.installed && !status.restoreRecoveryRequired {
                        continuousOperation(status)
                        lan(status)
                    }
                    if model.stack.redmineOnly && !isUninstalled { registration(status) }
                }
                if let trial = model.redmineTrialProgress, trial.sourceSite == site.id {
                    trialDetails(trial)
                }
                if status == nil && !isUninstalled && site.redmineTrial == nil {
                    Text(model.redmineStatusLabel(site)).font(.callout)
                    verifyButton
                    RedmineServiceControls(site: site, model: model)
                    if site.registrationMismatch { unregisterButton }
                }
                if let statusError, statusError != model.redmineServiceError(site) {
                    Label(statusError, systemImage: "exclamationmark.triangle")
                }
                Menu(appText("redmine.logs")) {
                    ForEach(RedmineLogService.allCases, id: \.self) { service in
                        Button(redmineServiceName(service)) { model.showRedmineLog(site.id, service: service) }
                    }
                }.disabled(model.busy)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: Binding(get: { trialBackups != nil }, set: { if !$0 { closeTrialPicker() } })) {
            if let selection = trialBackups, let candidate = updateResult?.candidate {
                DashboardPanel(title: appText("redmine.trial.action"), close: closeTrialPicker) {
                    if selection.backups.isEmpty {
                        Text(appText("redmine.trial.no-backups"))
                    } else {
                        Picker(appText("redmine.trial.choose-backup"), selection: $trialGeneration) {
                            ForEach(selection.backups) { backup in
                                Text(generationLabel(backup, shortID: true)).tag(Optional(backup.id))
                            }
                        }
                        if let backup = selection.backups.first(where: { $0.id == trialGeneration }) {
                            Text(appText("redmine.trial.confirm", selection.site, candidate.version, generationLabel(backup, shortID: true)))
                            Button(trialKey?.lastPathComponent ?? appText("redmine.select-cipher-key")) {
                                let picker = NSOpenPanel()
                                picker.allowsMultipleSelection = false
                                picker.resolvesAliases = false
                                if picker.runModal() == .OK { trialKey = picker.url }
                            }
                            if trialKey != nil {
                                Button(appText("redmine.clear-cipher-key")) { trialKey = nil }
                            }
                            Button(appText("redmine.trial.action")) {
                                model.tryRedmineUpdate(site, testID: selection.site, generation: backup.id,
                                    candidate: candidate, cipherKey: trialKey)
                                closeTrialPicker()
                            }.disabled(model.busy)
                        }
                    }
                }
            }
        }
        .confirmationDialog(appText("redmine.trial.remove"), isPresented: $removingTrial, titleVisibility: .visible) {
            Button(appText("redmine.trial.remove"), role: .destructive) { model.removeRedmineTrial(site) }
        } message: {
            Text(appText("redmine.trial.remove-confirm", site.id))
        }
        .sheet(isPresented: $confirmingEmptyInstall) {
            VStack(alignment: .leading, spacing: 12) {
                Text(appText("redmine.install-empty")).font(.headline)
                Text(appText(model.hasRedmineBackup(site) ? "redmine.install-empty-prefer-restore" : "redmine.install-empty-explanation"))
                HStack {
                    Spacer()
                    Button(appText("redmine.confirm-empty-install"), role: .destructive) {
                        confirmingEmptyInstall = false
                        guard isUninstalled else { return }
                        model.retryRedmineInstallation(site.id, locale: localeForRetry)
                    }.disabled(model.busy || !isUninstalled)
                    Button(appText("redmine.cancel"), role: .cancel) { confirmingEmptyInstall = false }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(width: 425)
        }
        .sheet(isPresented: Binding(get: { unregistrationPlan != nil }, set: { if !$0 { unregistrationPlan = nil } })) {
            if let plan = unregistrationPlan {
                DashboardPanel(title: appText("redmine.unregister-site"), close: { unregistrationPlan = nil }) {
                    Text(appText("redmine.unregister-confirmation", plan.name, plan.site))
                    Button(appText("redmine.unregister-site"), role: .destructive) {
                        model.unregisterRedmine(site.id, plan: plan)
                        unregistrationPlan = nil
                    }.disabled(model.busy)
                }
            }
        }
    }

    private func restoreConfirmation(_ generation: RedmineGeneration) -> some View {
        DashboardPanel(title: appText("redmine.restore"), close: closeRestore) {
            Text(appText(isUninstalled ? "redmine.restore-new-confirmation" : "redmine.restore-confirmation",
                         generationLabel(generation)))
            if !isUninstalled {
                Text(appText("redmine.restore-local-protection",
                             restoreDisplayText(model.stack.home.appending(path: "backups/redmine").path)))
            }
            Button(cipherKey?.lastPathComponent ?? appText("redmine.select-cipher-key")) {
                let picker = NSOpenPanel()
                picker.allowsMultipleSelection = false
                picker.resolvesAliases = false
                if picker.runModal() == .OK { cipherKey = picker.url }
            }
            Text(appText("redmine.generation-key-guidance")).font(.callout)
            if cipherKey != nil {
                Button(appText("redmine.clear-cipher-key")) { cipherKey = nil }
            } else {
                Button(appText("redmine.continue-without-key")) { confirmRestoreWithoutKey = true }
                    .disabled(model.busy)
            }
            Button(appText("redmine.restore"), role: .destructive) {
                model.restoreRedmine(site.id, generation: generation.id, key: cipherKey)
                closeRestore()
            }.disabled(model.busy)
        }
        .alert(appText("redmine.restore-without-key"), isPresented: $confirmRestoreWithoutKey) {
            Button(appText("redmine.continue-without-key"), role: .destructive) {
                model.restoreRedmine(site.id, generation: generation.id, key: nil, withoutKey: true)
                closeRestore()
            }
            Button(appText("redmine.cancel"), role: .cancel) {}
        } message: {
            Text(appText("redmine.without-key-confirmation"))
        }
    }

    private struct StatusRequest: Equatable {
        let busy: Bool
        let revision: UUID
    }

    @MainActor
    private func refreshStatus(previous: RedmineStatus?) async -> RedmineStatus? {
        do {
            let (result, network) = try await model.readRedmineStatus(site, previous: previous)
            guard !Task.isCancelled else { return nil }
            if status?.lanSettings != result.lanSettings {
                lanSettings = result.lanSettings ?? .init()
                lanInput = RedmineLANInput(lan: lanSettings.manual)
                if lanSettings.mode == .manual { lanDetails = true }
            }
            switch network {
            case .success(let value):
                lanNetwork = value
                lanNetworkError = nil
            case .failure(let error):
                lanNetwork = nil
                lanNetworkError = error.localizedDescription
            case nil:
                lanNetwork = nil
                lanNetworkError = nil
            }
            status = result
            statusError = nil
            return result
        } catch {
            guard !Task.isCancelled else { return nil }
            status = nil
            statusError = RedmineServiceObservation.withServiceGuidance(restoreDisplayText(model.stack.redacted(error.localizedDescription)))
            return nil
        }
    }

    private var updateCheck: some View {
        VStack(alignment: .leading, spacing: 6) {
            WrappingRow(spacing: 8) {
                Button(appText("redmine.check-for-updates")) {
                    checkingUpdates = true
                    updateResult = nil
                    updateError = nil
                    Task {
                        defer { checkingUpdates = false }
                        do {
                            updateResult = try await model.checkRedmineUpdates(site)
                        } catch {
                            updateError = model.stack.redacted(error.localizedDescription)
                        }
                    }
                }
                .disabled(checkingUpdates || model.busy || status?.restoreRecoveryRequired == true)
                if updateResult?.candidate != nil, status == nil || status?.version == updateResult?.installedVersion {
                    Button(appText("redmine.trial.action")) {
                        loadingTrialBackups = true
                        updateError = nil
                        Task {
                            defer { loadingTrialBackups = false }
                            do {
                                let selection = try await model.redmineTrialBackups(site)
                                trialGeneration = selection.backups.first?.id
                                trialBackups = selection
                            } catch {
                                updateError = model.stack.redacted(error.localizedDescription)
                            }
                        }
                    }.disabled(model.busy || loadingTrialBackups || status?.restoreRecoveryRequired == true)
                }
            }
            if checkingUpdates {
                ProgressView(appText("redmine.checking-for-updates")).font(.callout)
            }
            if let updateResult, status == nil || status?.version == updateResult.installedVersion {
                ForEach(updateResult.messages, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
            }
            if loadingTrialBackups { ProgressView().controlSize(.small) }
            if let updateError {
                Label(updateError, systemImage: "exclamationmark.triangle").textSelection(.enabled)
            }
        }
    }

    private func closeTrialPicker() {
        trialBackups = nil
        trialGeneration = nil
        trialKey = nil
    }

    @ViewBuilder
    private func trialDetails(_ trial: RedmineTrial) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(appText("redmine.trial.details", trial.site, trial.sourceSite, trial.candidateVersion)).font(.headline)
            Text(appText("redmine.trial.backup", AppLocalization.date(trial.backupCreatedAt)))
            let stage = RedmineTrialPresentation.stage(trial.stage, outcome: trial.outcome, active: model.busy)
            if model.busy && trial.outcome == .running {
                ProgressView(stage)
            } else {
                Text(stage)
            }
            if site.id == trial.site {
                Toggle(appText("redmine.enable-lan"), isOn: .constant(false)).disabled(true)
            }
            if !trial.excludedThemes.isEmpty {
                Text(appText("redmine.trial.themes", trial.excludedThemes.joined(separator: ", ")))
            }
            if let reason = trial.reason {
                Label(model.stack.redacted(reason), systemImage: "exclamationmark.triangle").textSelection(.enabled)
            }
            if let counts = trial.counts {
                Text(appText("redmine.trial.counts", String(counts["issues", default: 0]), String(counts["attachments", default: 0])))
            }
            if let url = trial.url {
                Text(url.absoluteString).textSelection(.enabled)
                if site.id == trial.site && status?.responding == true {
                    Link(appText("redmine.trial.open"), destination: url)
                }
            }
        }.font(.callout)
    }

    @ViewBuilder
    private func installation(_ progress: RedmineInstallationProgress) -> some View {
        Text(appText("redmine.install-progress")).font(.headline)
        ForEach(Array(progress.stages.enumerated()), id: \.offset) { entry in
            Text(entry.element).font(.callout).textSelection(.enabled)
        }
        if let failure = progress.failure {
            Label(appText("redmine.install-failure", progress.currentStage, failure), systemImage: "exclamationmark.triangle")
                .textSelection(.enabled)
            if canEditInitialLocale { initialLocaleField }
            Button(appText("redmine.retry")) { model.retryRedmineInstallation(site.id, locale: localeForRetry) }
                .disabled(model.busy || status?.restoreRecoveryRequired == true)
        } else if progress.complete {
            Text(appText("redmine.install-done"))
            Button(appText("redmine.save")) { model.saveRedmine(site.id) }
                .disabled(status.map { !availability($0).canManage } ?? true)
        } else {
            ProgressView(progress.currentStage)
        }
    }

    private var canEditInitialLocale: Bool {
        status?.canChooseInitialLocale == true
    }

    private var localeForRetry: String? {
        canEditInitialLocale ? retryLocale?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private var initialLocaleField: some View {
        TextField(appText("redmine.initial-language"), text: Binding(
            get: { retryLocale ?? progress?.locale ?? status?.initialLocale ?? "ja" },
            set: { retryLocale = $0 }
        )).disabled(model.busy)
    }

    private func availability(_ status: RedmineStatus) -> RedmineAvailability {
        RedmineAvailability(installed: status.installed, running: status.supervisorPID != nil || status.agentLoaded || !status.services.isEmpty,
                            responding: status.responding, recovery: status.restoreRecoveryRequired,
                            busy: model.busy, passwordVerified: model.redmineLANVerified.contains(site.id),
                            databaseOnly: status.scope == .db, importedFromBackup: status.importedFromBackup,
                            unregistration: status.unregistration?.stage)
    }

    @ViewBuilder
    private func overview(_ status: RedmineStatus) -> some View {
        let actions = availability(status)
        LabeledContent(appText("redmine.version"), value: status.version)
        if let url = status.webURL {
            LabeledContent(appText("redmine.site-url"), value: url.absoluteString).textSelection(.enabled)
        }
        if !model.stack.redmineOnly {
            LabeledContent(appText("redmine.service-status"), value: model.redmineStatusLabel(site))
        }
        if !model.stack.redmineOnly && status.installed && status.unregistration == nil {
            ForEach([RedmineLogService.puma, .httpd, .mariadb], id: \.self) { service in
                let record = service == .httpd ? "apache" : service.rawValue
                LabeledContent(redmineServiceName(service), value: appText(
                    status.services[record] == nil ? "redmine.stopped" : "redmine.running"
                ))
            }
        }
        LabeledContent(appText("redmine.agent"), value: appText(status.agentLoaded ? "redmine.agent-loaded" :
            status.agentInstalled ? "redmine.agent-installed" : "redmine.agent-unregistered"))
        if let reason = status.usageReason { DatabaseAdminText(reason) }
        RedmineServiceControls(site: site, model: model)
        if let url = status.webURL {
            Button(appText("dashboardView.open-site")) { NSWorkspace.shared.open(url) }
                .disabled(!actions.canOpen)
        }
        if model.canFocusDatabaseAdmin(site) {
            Button(appText("redmine.open-database-admin")) { model.focusDatabaseAdmin(site) }
        }
    }

    private func componentVersions(_ components: RedmineComponents) -> some View {
        let version = DashboardServiceGroups.RedmineSite.versionLabel
        return Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
            GridRow {
                LabeledContent("Apache", value: version(components.apache.version))
                LabeledContent("Puma", value: version(components.puma.version))
            }
            GridRow {
                LabeledContent("MariaDB", value: version(components.mariaDB.version))
                LabeledContent("Ruby", value: version(components.ruby))
            }
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func registration(_ status: RedmineStatus) -> some View {
        if let state = status.unregistration {
            Label(appText(RedmineRegistrationPresentation.key(state.stage)), systemImage: "link.badge.minus")
            if state.stage == .unregistered {
                Text(appText("redmine.reattach-or-restore")).foregroundStyle(.secondary)
                Button(appText("redmine.reattach")) { model.reattachRedmine(site.id) }
                    .disabled(model.busy || status.restoreRecoveryRequired)
            } else {
                if !state.completed.isEmpty {
                    let done = state.completed.map { appText("redmine.unregister-stage." + $0.rawValue) }
                    Text(appText("redmine.unregister-stages-completed", done.joined(separator: " / ")))
                }
                let stages = state.remaining.map { appText("redmine.unregister-stage." + $0.rawValue) }
                Text(appText("redmine.unregister-remaining", stages.joined(separator: " / ")))
                if state.waitingForDaemon {
                    Text(appText("redmine.unregister-daemon-wait"))
                    Text(state.daemonRemovalCommands.joined(separator: "\n")).textSelection(.enabled)
                    Button(appText("redmine.copy-daemon-removal")) {
                        DashboardModel.copyRedmineText(state.daemonRemovalCommands.joined(separator: "\n"))
                    }
                }
                WrappingRow(spacing: 8) {
                    Button(appText("redmine.retry")) { model.unregisterRedmine(site.id) }
                    Button(appText("redmine.unregister-cancel")) { model.cancelRedmineUnregistration(site.id) }
                }.disabled(model.busy)
            }
        } else {
            unregisterButton
        }
    }

    @ViewBuilder
    private var unregisterButton: some View {
        Button(appText("redmine.unregister-site")) {
            Task {
                do {
                    unregistrationPlan = try await model.redmineUnregistrationPlan(site.id)
                    planError = nil
                } catch { planError = error.localizedDescription }
            }
        }.disabled(model.busy || status?.restoreRecoveryRequired == true)
        if let planError { Text(planError).foregroundStyle(.secondary) }
    }

    private func control(_ action: RedmineControl, enabled: Bool) -> some View {
        Button(appText(action.key)) { model.controlRedmine(site.id, action: action) }.disabled(!enabled)
    }

    @ViewBuilder
    private var handoffRestore: some View {
        if model.stack.redmineOnly {
            Text(appText("redmine.generations")).font(.headline)
            backupKeepSetting
        }
        if let history = model.redmineHistory(site) {
            let candidates = history.headGenerations
            if candidates.isEmpty {
                Text(appText(history.issues.isEmpty ? "redmine.handoff-no-backup" : "redmine.handoff-no-candidate"))
            } else {
                if history.hasBranches {
                    Label(appText("redmine.handoff-choose-head"), systemImage: "arrow.triangle.branch")
                }
                ForEach(candidates) { generation in
                    generationRow(generation, state: "redmine.periodic-verified",
                                  destination: sharedDestination(isLegacy: history.legacyGenerationIDs.contains(generation.id)))
                    Button(appText("redmine.restore-on-this-mac")) { pendingRestore = generation }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || status?.restoreRecoveryRequired == true)
                        .accessibilityHint(generationLabel(generation))
                }
                Text(appText("redmine.handoff-receipt-check")).font(.callout).foregroundStyle(.secondary)
                Text(appText("redmine.handoff-source-stop")).font(.callout).foregroundStyle(.secondary)
            }
            generationIssues(history.issues)
        }
    }

    @ViewBuilder
    private var backupKeepSetting: some View {
        if let creationID = site.redmineCreationID {
            let keep = Binding(get: { status?.backupKeepOverride ?? model.redmineSchedule.keep },
                               set: { model.configureRedmineBackupKeep($0, site: site.id, creationID: creationID) })
            Stepper(value: keep, in: RedmineBackupSchedule.keepRange) {
                LabeledContent(appText("redmine.site-keep"), value: String(keep.wrappedValue))
            }
            .disabled(model.busy || status == nil || status?.unregistration != nil)
            Text(appText("redmine.site-keep-timing")).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func generationIssues(_ issues: [String]) -> some View {
        ForEach(Array(issues.enumerated()), id: \.offset) { issue in
            Label(restoreDisplayText(issue.element), systemImage: "exclamationmark.triangle")
                .font(.callout).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func backupResults(_ activity: RedmineBackupActivity, status: RedmineStatus) -> some View {
        let history = activity.history
        LabeledContent(appText("redmine.run.last"), value: RedmineRunPresentation.date(activity.lastAttempt))
        LabeledContent(appText("redmine.last-save"), value: RedmineRunPresentation.date(activity.lastLocal))
        LabeledContent(appText("redmine.last-publish"), value: RedmineRunPresentation.date(activity.lastPublished))
        Text(appText("redmine.run.scope")).font(.callout).foregroundStyle(.secondary)
        if activity.lastLocal == nil, let created = status.lastLocalSaveAt {
            LabeledContent(appText("redmine.run.created"), value: date(created))
        }
        if activity.lastPublished == nil, let first = status.lastPublishedAt {
            LabeledContent(appText("redmine.run.first"), value: date(first))
        }
        if let first = activity.firstLabel(local: status.lastLocalSaveAt) {
            Text(first)
        } else {
            LabeledContent(appText("redmine.periodic-next"), value: activity.times?.retryLabel ?? activity.next.label)
        }
        LabeledContent(appText("redmine.pending"), value: String(activity.pendingCount))
        if activity.pendingCount > 0 {
            Text(appText("redmine.run.pending", site.id)).font(.callout).textSelection(.enabled)
        }
        if let failure = history?.periodicFailureInfo ?? model.periodicFailure(site) {
            Label(appText(history?.periodicExhausted == true ? "redmine.run.exhausted" : "redmine.run.warning"),
                  systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(RedmineRunPresentation.guidance(failure)).font(.callout)
        }
        if let history {
            DisclosureGroup(appText("redmine.run.history")) {
                if history.runs.isEmpty { Text(appText("redmine.none-yet")) }
                ForEach(history.runs) { run in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(RedmineRunPresentation.heading(run)).bold()
                        let mac = run.generationID.flatMap { status.backupSourceMacs?[$0] }
                        Text(RedmineRunPresentation.detail(run, mac: mac)).foregroundStyle(.secondary)
                        if let code = run.causeCode, code != .unknown {
                            Text(RedmineRunPresentation.cause(code, measurement: run.measurement))
                        } else if let cause = run.cause, cause != .other {
                            Text(appText("redmine.run.cause." + cause.rawValue))
                        }
                        if let action = RedmineRunPresentation.guidance(for: run) { Text(action) }
                    }
                    .font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                }
            }
        } else {
            Label(appText("redmine.run.corrupt"), systemImage: "exclamationmark.triangle")
        }
    }

    @ViewBuilder
    func generations(_ status: RedmineStatus) -> some View {
        let actions = availability(status)
        let service = model.redmineServiceState(site)
        let stopped = status.installed && (service == .stopped || service == .databaseOnly || service == .startupFailed)
        Divider()
        Text(appText("redmine.generations")).font(.headline)
        if model.stack.redmineOnly { backupKeepSetting }
        let activity = model.backupActivity(site, status: status)
        let backup = activity.times
        backupResults(activity, status: status)
        LabeledContent(appText("redmine.last-success"), value: date(backup?.success ?? status.saveStatus?.lastSuccessAt))
        if stopped, status.saveStatus?.mayHaveUnsavedChangesAtStop == true {
            Label(appText("redmine.stop-unsaved"), systemImage: "exclamationmark.triangle").font(.callout)
        }
        if let failure = backup?.failure ?? status.saveStatus?.lastFailureReason {
            LabeledContent(appText("redmine.last-failure", date(backup?.failureDate ?? status.saveStatus?.lastFailureAt))) {
                Text(restoreDisplayText(failure)).textSelection(.enabled)
            }
        }
        if let pruning = status.saveStatus?.pruning {
            if pruning.overLimit, let remaining = pruning.remaining {
                Label(appText("redmine.periodic-over-limit", String(remaining), String(pruning.limit)),
                      systemImage: "exclamationmark.triangle")
                let reasons = Array(Set(pruning.kept.values.flatMap { $0 })).sorted()
                ForEach(reasons, id: \.self) { Text($0).font(.callout) }
            }
            generationIssues(pruning.issues.filter { !status.generationIssues.contains($0) } +
                pruning.interrupted.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
                    pruning.interrupted[id].map { appText("redmine.periodic-prune-interrupted", id.uuidString, $0) }
                })
        }
        if status.hasGenerationBranches {
            Label(appText("redmine.branched"), systemImage: "exclamationmark.triangle")
        }
        generationIssues(status.generationIssues)
        let webStopped = status.components?.apache.state == .stopped && status.components?.puma.state == .stopped
            && model.redmineServiceState(site) != .unavailable && model.redmineServiceState(site) != .scopePending
        if let creation = site.redmineCreationID, status.installed, status.unregistration == nil {
            Button(appText("redmine.save-to-shared")) { model.saveRedmine(site.id, handoffFrom: creation) }
                .buttonStyle(.borderedProminent)
                .disabled(!actions.canManage || !webStopped || status.scope == .db || status.usageReason != nil)
            if !webStopped {
                Text(appText("redmine.handoff-stop-web")).font(.callout)
            } else if status.scope == .db {
                Text(appText("redmine.release-supervisor")).font(.callout)
            }
            Text(appText("redmine.handoff-after-save")).font(.callout).foregroundStyle(.secondary)
        }
        Button(appText("redmine.save")) { model.saveRedmine(site.id) }.disabled(!actions.canManage)
        if let creation = site.redmineCreationID, status.installed {
            Button(appText("redmine.open-backup-folder")) { model.openRedmineBackupFolder(site.id, creationID: creation) }
                .disabled(model.busy || model.configuration == nil || status.unregistration != nil)
        }
        if !status.pendingGenerations.isEmpty {
            Text(appText("redmine.pending")).font(.subheadline.bold())
            ForEach(status.pendingGenerations) { generation in
                LabeledContent(generationLabel(generation)) {
                    Button(appText("redmine.publish")) { model.publishRedmine(site.id, generation: generation.id) }
                        .disabled(!actions.canManage)
                }
            }
        }
        if status.hasGenerationBranches, let history = model.redmineHistory(site) {
            Text(appText("redmine.handoff-choose-head"))
            ForEach(history.headGenerations) { generation in
                Button {
                    pendingRestore = generation
                } label: {
                    generationRow(generation, state: "redmine.periodic-verified",
                                  destination: sharedDestination(isLegacy: history.legacyGenerationIDs.contains(generation.id)))
                }
                    .disabled(!model.canRestoreGeneration(site, status: status))
            }
        }
        let shared = Set(status.availableGenerations.map(\.id))
        let local = (status.localVerifiedGenerations ?? []).filter { !shared.contains($0.id) && status.unregistration == nil }
        let restorable = (status.availableGenerations + local).sorted { $0.createdAt > $1.createdAt }
        if !restorable.isEmpty {
            DisclosureGroup(appText("redmine.choose-generation")) {
                ForEach(restorable) { generation in
                    LabeledContent {
                        Button(appText("redmine.restore")) { pendingRestore = generation }
                    } label: {
                        generationRow(generation, state: "redmine.periodic-verified",
                                      destination: shared.contains(generation.id) ? sharedDestination(status, generation) : "redmine.periodic-local")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.disabled(!model.canRestoreGeneration(site, status: status))
        }
        verifyButton
        let pruning = status.pruningGenerations ?? []
        let pruned = status.prunedGenerations ?? []
        if !pruning.isEmpty || !pruned.isEmpty {
            DisclosureGroup(appText("redmine.periodic-pruned-list")) {
                ForEach(pruning.reversed()) { generation in
                    generationRow(generation, state: status.legacyGenerationIDs?.contains(generation.id) == true
                        ? "redmine.periodic-pruned" : "redmine.periodic-pruning", destination: sharedDestination(status, generation))
                }
                ForEach(pruned.reversed()) { generation in
                    generationRow(generation, state: "redmine.periodic-pruned", destination: sharedDestination(status, generation))
                }
            }
        }
    }

    private var verifyButton: some View {
        Button(appText("redmine.verify")) { showingVerification = true }
            .disabled(model.busy || site.redmineCreationID == nil)
    }

    private var cleanupLabels: [RedmineGenerationCopy: String] {
        let history = model.redmineHistory(site)
        let legacy = status?.legacyGenerationIDs ?? history?.legacyGenerationIDs ?? []
        var labels: [RedmineGenerationCopy: String] = [:]
        for (items, key) in [(status?.prunedGenerations ?? history?.prunedGenerations ?? [], "redmine.periodic-pruned"),
                             (status?.pruningGenerations ?? history?.pruningGenerations ?? [], "redmine.periodic-pruning")] {
            for item in items {
                labels[.init(generation: item.id, source: legacy.contains(item.id) ? .legacy : .shared)] = appText(key)
            }
        }
        return labels
    }

    private var knownCopies: [RedmineGenerationCopy: RedmineGeneration] {
        var copies: [RedmineGenerationCopy: RedmineGeneration] = [:]
        let history = model.redmineHistory(site)
        let legacy = status?.legacyGenerationIDs ?? history?.legacyGenerationIDs ?? []
        for item in status?.availableGenerations ?? history?.generations ?? [] {
            copies[.init(generation: item.id, source: legacy.contains(item.id) ? .legacy : .shared)] = item
        }
        let pending = Set(status?.pendingGenerations.map(\.id) ?? [])
        for item in status?.localVerifiedGenerations ?? [] {
            copies[.init(generation: item.id, source: pending.contains(item.id) ? .pending : .retained)] = item
        }
        return copies
    }

    private func sharedDestination(_ status: RedmineStatus, _ generation: RedmineGeneration) -> String {
        sharedDestination(isLegacy: status.legacyGenerationIDs?.contains(generation.id) == true)
    }

    private func sharedDestination(isLegacy: Bool) -> String {
        isLegacy ? "redmine.legacy-backup-folder" : "redmine.periodic-shared"
    }

    private func generationRow(_ generation: RedmineGeneration, state: String, destination: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(generationLabel(generation, shortID: true)).help(generationLabel(generation))
            Text([appText("redmine.periodic-kind." + (generation.backupKind?.rawValue ?? "unknown")),
                  appText(state), destination.map { appText($0) }].compactMap { $0 }.joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func date(_ date: Date?) -> String {
        date.map(AppLocalization.date) ?? appText("redmine.none-yet")
    }

    private func generationLabel(_ generation: RedmineGeneration, shortID: Bool = false) -> String {
        let id = generation.id.uuidString
        return [AppLocalization.date(generation.createdAt), generation.sourceMac.map(restoreDisplayText), shortID ? String(id.prefix(8)) : id]
            .compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private func continuousOperation(_ status: RedmineStatus) -> some View {
        let actions = availability(status)
        Divider()
        Text(appText("redmine.continuous")).font(.headline)
        if actions.databaseOnly { Text(appText("redmine.release-supervisor")) }
        Text(appText("redmine.agent-explanation")).foregroundStyle(.secondary)
        WrappingRow(spacing: 8) {
            if status.agentInstalled || status.agentLoaded {
                control(.unregister, enabled: actions.canManage)
            } else {
                control(.register, enabled: actions.canRegisterAgent)
            }
            Button(appText("redmine.export-daemon")) {
                let picker = NSSavePanel()
                picker.allowedContentTypes = [.propertyList]
                picker.nameFieldStringValue = status.launchdLabel + ".plist"
                if picker.runModal() == .OK, let url = picker.url {
                    model.exportRedmineDaemon(site.id, destination: url)
                }
            }.disabled(!actions.canManage)
        }
    }

    @ViewBuilder
    private func lan(_ status: RedmineStatus) -> some View {
        let actions = availability(status)
        let showsPreview = actions.showsLANPreview(settings: lanSettings, input: lanInput, saved: status.lanSettings)
        Divider()
        Text(appText("redmine.lan")).font(.headline)
        Text(appText("redmine.lan-http")).foregroundStyle(.secondary)
        if let url = status.activeWebURL {
            Text(appText("redmine.lan-current")).font(.subheadline.bold())
            LabeledContent(appText("redmine.site-url"), value: url.absoluteString).textSelection(.enabled)
            if let active = status.activeLAN, let binding = active.binding {
                lanBinding(binding, interface: active.interfaceLabel)
            }
        }
        if let issue = status.activeLAN?.passwordIssue {
            Text(appText("redmine.lan-not-applied")).font(.subheadline.bold())
            Text(issue.reason).foregroundStyle(.secondary)
        }
        if status.lanChangesPending || !actions.running || actions.databaseOnly || status.startupFailure != nil {
            Text(appText("redmine.lan-next")).font(.subheadline.bold())
            if let saved = status.lanSettings {
                Text(appText(saved.enabled ? "redmine.lan-on" : "redmine.lan-off"))
                if saved.enabled {
                    if let binding = saved.manual, saved.mode == .manual {
                        lanBinding(binding, interface: nil)
                    } else if let preview = lanNetwork?.preview(saved) {
                        if let binding = preview.configuration?.binding {
                            lanBinding(binding, interface: preview.configuration?.interfaceLabel)
                        } else if let reason = preview.reason {
                            if let port = saved.automaticPort {
                                LabeledContent(appText("redmine.lan-port"), value: String(port))
                            }
                            Text(reason).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        if !actions.importedFromBackup && (status.activeLANURL == nil || status.lanChangesPending) {
            Text(appText("redmine.lan-password-required")).foregroundStyle(.secondary)
            WrappingRow(spacing: 8) {
                Button(appText("redmine.start-on-this-mac")) { model.controlRedmineSite(site, action: .start) }
                    .disabled(!model.canControlRedmine(site, action: .start))
                Button(appText("redmine.open-password-page")) {
                    if let url = actions.passwordURL(status.activeWebURL) { NSWorkspace.shared.open(url) }
                }.disabled(actions.passwordURL(status.activeWebURL) == nil)
            }
            Text(appText("redmine.change-password-in-browser")).foregroundStyle(.secondary)
            Button(appText("redmine.verify-password")) { model.verifyRedmineLAN(site) }
                .disabled(!actions.canVerifyLAN)
            if actions.showsPasswordVerified {
                Text(appText("redmine.password-verified")).foregroundStyle(.secondary)
                if status.lanSettings?.enabled == true && status.lanChangesPending {
                    Text(appText("redmine.restart-to-apply-lan")).foregroundStyle(.secondary)
                    Button(appText("redmine.restart")) { model.controlRedmineSite(site, action: .restart) }
                        .disabled(!model.canControlRedmine(site, action: .restart))
                }
            }
        }
        if actions.canDisableLAN(status.lanSettings) {
            Button(appText("redmine.disable-lan")) { model.disableRedmineLAN(site) }
        }
        if status.startupFailure != nil && actions.running && status.lanSettings?.enabled != true {
            Text(appText("redmine.stop-failed-agent-before-start")).foregroundStyle(.secondary)
            Button(RedmineServicePresentation.stopLabel(site: site.name, retrying: model.redmineServiceState(site) == .stopFailed)) {
                model.controlRedmineSite(site, action: .stop)
            }.disabled(!model.canControlRedmine(site, action: .stop))
        }
        if actions.importedFromBackup && status.lanSettings?.enabled != true {
            Button(appText("redmine.start-on-this-mac")) { model.controlRedmineSite(site, action: .start) }
                .disabled(!model.canControlRedmine(site, action: .start))
        }
        VStack(alignment: .leading) {
            Toggle(appText("redmine.enable-lan"), isOn: $lanSettings.enabled)
            if lanSettings.mode == .automatic {
                Text(appText("redmine.lan-auto"))
                Picker(appText("redmine.lan-use-interface"), selection: $lanSettings.interface) {
                    Text(appText("redmine.lan-interface-default")).tag(String?.none)
                    ForEach(eligibleInterfaces, id: \.interface) { candidate in
                        Text("\(candidate.label) · \(candidate.address)").tag(Optional(candidate.interface))
                    }
                    if let selected = lanSettings.interface, !eligibleInterfaces.contains(where: { $0.interface == selected }) {
                        Text(selected).tag(Optional(selected))
                    }
                }
                ForEach(Array((lanNetwork?.candidates ?? []).enumerated()), id: \.offset) { _, candidate in
                    if let reason = candidate.reason {
                        Text("\(candidate.label) · \(candidate.address) · \(reason)").foregroundStyle(.secondary)
                    }
                }
                if showsPreview { automaticLANPreview }
            }
            DisclosureGroup(appText("redmine.lan-details"), isExpanded: $lanDetails) {
                Picker(appText("redmine.lan-mode"), selection: $lanSettings.mode) {
                    Text(appText("redmine.lan-auto")).tag(RedmineLANSettings.Mode.automatic)
                    Text(appText("redmine.lan-manual")).tag(RedmineLANSettings.Mode.manual)
                }
                if lanSettings.mode == .manual {
                    LabeledContent(appText("redmine.lan-address")) {
                        TextField(appText("redmine.lan-address"), text: $lanInput.address, prompt: Text("192.168.1.10"))
                            .labelsHidden()
                    }
                    LabeledContent(appText("redmine.lan-port")) {
                        TextField(appText("redmine.lan-port"), text: $lanInput.port, prompt: Text("8081"))
                            .labelsHidden()
                    }
                    LabeledContent(appText("redmine.lan-allowlist")) {
                        TextField(appText("redmine.lan-allowlist"), text: $lanInput.allowlist, prompt: Text("192.168.1.0/24"))
                            .labelsHidden()
                    }
                    if showsPreview, let binding = try? lanInput.configuration() {
                        VStack(alignment: .leading) {
                            lanPreviewHeading
                            lanBinding(binding, interface: nil)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Button(appText("redmine.update-lan")) {
                model.configureRedmineLAN(site, settings: lanSettings, input: lanSettings.mode == .manual && !lanInput.isEmpty ? lanInput : nil)
            }
        }.disabled(!actions.canEditLAN)
    }

    private var lanPreviewHeading: some View {
        Text(appText(lanSettings.enabled ? "redmine.lan-preview" : "redmine.lan-preview-disabled"))
            .font(.subheadline.bold())
    }

    @ViewBuilder
    private var automaticLANPreview: some View {
        if let lanNetwork {
            lanPreviewHeading
            switch Result(catching: { try RedmineAutomaticLANPresentation(network: lanNetwork, settings: lanSettings) }) {
            case .success(let preview):
                if lanSettings.interface == nil {
                    LabeledContent(appText("redmine.lan-interface"), value: preview.interfaceLabel)
                }
                LabeledContent(appText("redmine.lan-address"), value: preview.address)
                LabeledContent(appText("redmine.lan-allowed-sources"), value: preview.cidr)
                LabeledContent(appText("redmine.lan-port"), value: preview.portText)
                if let url = preview.url {
                    LabeledContent(appText("redmine.lan-url"), value: url.absoluteString).textSelection(.enabled)
                }
            case .failure(let error):
                lanManualFallback(error.localizedDescription)
            }
        } else if let lanNetworkError {
            lanPreviewHeading
            lanManualFallback(lanNetworkError)
        }
    }

    private var eligibleInterfaces: [RedmineLANCandidate] {
        var seen: Set<String> = []
        return (lanNetwork?.candidates ?? []).filter { $0.reason == nil && seen.insert($0.interface).inserted }
    }

    private func lanManualFallback(_ reason: String) -> some View {
        VStack(alignment: .leading) {
            Text(reason).foregroundStyle(.secondary)
            Button(appText("redmine.lan-manual")) {
                lanDetails = true
                lanSettings.mode = .manual
            }
        }
    }

    @ViewBuilder
    private func lanBinding(_ binding: RedmineLAN, interface: String?) -> some View {
        if let interface { LabeledContent(appText("redmine.lan-interface"), value: interface) }
        LabeledContent(appText("redmine.lan-address"), value: binding.address)
        LabeledContent(appText("redmine.lan-port"), value: String(binding.port))
        LabeledContent(appText("redmine.lan-allowed-sources"), value: binding.allowed.joined(separator: ", "))
        if let url = binding.url {
            LabeledContent(appText("redmine.lan-url"), value: url.absoluteString).textSelection(.enabled)
        }
    }

    private func closeRestore() {
        pendingRestore = nil
        cipherKey = nil
    }
}

struct RedmineServiceControls: View {
    let site: DashboardSite
    @ObservedObject var model: DashboardModel

    var body: some View {
        let state = model.redmineServiceState(site)
        VStack(alignment: .leading, spacing: 4) {
            WrappingRow(spacing: 8) {
                if state == .starting || state == .stopping {
                    ProgressView().controlSize(.small).accessibilityLabel(state.label)
                }
                ForEach([RedmineControl.start, .stop, .restart], id: \.self) { action in
                    let label = action == .stop
                        ? RedmineServicePresentation.stopLabel(site: site.name, retrying: state == .stopFailed)
                        : appText(action.key)
                    let target = action == .stop ? label : appText("redmine.service-action-site", label, site.name)
                    Button(label) { model.controlRedmineSite(site, action: action) }
                        .accessibilityLabel(target)
                        .help(target)
                        .disabled(!model.canControlRedmine(site, action: action))
                }
            }
            if let error = model.redmineServiceError(site) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).textSelection(.enabled)
            }
        }
    }
}

func redmineServiceName(_ service: RedmineLogService) -> String {
    appText("redmine.service." + service.rawValue)
}

enum RedmineTrialPresentation {
    static func progress(_ current: RedmineTrial?, afterRemoving site: String) -> RedmineTrial? {
        current?.site == site ? nil : current
    }

    static func stage(_ stage: RedmineTrialStage, outcome: RedmineTrial.Outcome, active: Bool) -> String {
        let suffix = outcome == .running && !active ? "interrupted" : outcome.rawValue
        return appText("redmine.trial.outcome." + suffix, stage.label)
    }
}

struct RestoreProgressPanel: View {
    @ObservedObject var model: DashboardModel
    let progress: RestoreProgress
    var inSheet = false
    @State private var status: RedmineStatus?
    @State private var locations: [URL] = []

    private var site: DashboardSite? {
        model.configuration?.sites.first(where: progress.matches)
    }

    var body: some View {
        RestoreProgressView(progress: progress, service: service, locations: locations,
                recoveryRequired: model.busy ? nil : status?.restoreRecoveryRequired,
                start: canStart ? { if let site { model.controlRedmineSite(site, action: .start) } } : nil,
                open: openAction, recover: recoveryAction, backup: backupAction, close: {
                    model.closeRestore(progress.id)
                    if inSheet { model.panel = nil }
                })
            .padding(14)
        .task(id: model.busy ? nil : model.configurationRevision) {
            status = nil
            locations = []
            guard !model.busy, progress.end != nil, let site else { return }
            var previous: RedmineStatus?
            while !Task.isCancelled {
                let value = try? await model.readRedmineStatus(site, previous: previous).0
                let files = await Task.detached { () -> [URL] in
                    guard let root = value?.dataDirectory.deletingLastPathComponent() else { return [] }
                    return ["state/restore.json", "state/install.json", "logs/bundler.log", "logs/mariadb-install.log",
                            "logs/launchd.log", "logs/supervisor-direct.log", "logs/mariadb.log", "logs/puma.log", "logs/apache.log"]
                        .map { root.appending(path: $0) }
                        .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                }.value
                guard !Task.isCancelled else { return }
                status = value
                locations = files
                previous = value
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    private var service: String {
        if let site, let status, !model.busy {
            let state = model.redmineServiceState(site)
            if status.responding && state == .running { return appText("restore.responding") }
            if status.installed && !status.responding && state == .stopped { return appText("redmine.stopped") }
            if progress.recovery != nil {
                switch state {
                case .databaseOnly, .unresponsive, .startupFailed, .stopFailed, .scopePending, .installRequired:
                    return state.label
                default: break
                }
            }
        }
        if progress.succeeded, progress.steps.contains(.placeSite) { return appText("restore.placedStopped") }
        return appText("redmine.state-unverified")
    }

    private var canStart: Bool {
        guard let site, let status, status.installed, !status.restoreRecoveryRequired, !status.responding,
              status.unregistration == nil else { return false }
        return model.canControlRedmine(site, action: .start)
    }

    private var openAction: (() -> Void)? {
        guard let site, let status, status.responding, let url = status.webURL, !status.restoreRecoveryRequired,
              status.unregistration == nil, !model.busy, model.redmineServiceState(site) == .running else { return nil }
        return { NSWorkspace.shared.open(url) }
    }

    private var backupAction: (() -> Void)? {
        guard model.configuration?.dataFolder.hasRegistry == true, progress.succeeded, let site, let status, status.installed, !model.busy,
              status.unregistration == nil, !status.restoreRecoveryRequired else { return nil }
        return {
            model.closeRestore(progress.id)
            if inSheet { model.panel = nil }
            model.saveRedmine(site.id)
        }
    }

    private var recoveryAction: (() -> Void)? {
        guard !progress.importing, let site, !model.busy, status?.restoreRecoveryRequired == true,
              model.configuration?.dataFolder.hasRegistry == true || model.configuration?.dataFolder.allowsLocalRestore == true else { return nil }
        return {
            status = nil
            model.controlRedmine(site.id, action: .recover)
        }
    }
}

struct RestoreProgressView: View {
    let progress: RestoreProgress
    var service: String
    var locations: [URL] = []
    var recoveryRequired: Bool?
    var start: (() -> Void)?
    var open: (() -> Void)?
    var recover: (() -> Void)?
    var backup: (() -> Void)?
    var embedded = false
    var extraDetails: AnyView?
    let close: () -> Void
    @State var expanded = false
    var showsClose = true

    private var title: String {
        let suffix = progress.failure != nil ? "failed" : progress.succeeded ? "success" : "running"
        switch progress.operation {
        case .restore: return appText((progress.importing ? "progress.generation." : "restore.") + suffix)
        case .verify: return appText("redmine.verify")
        case .hyperV(let check): return appText((check ? "progress.inspect." : "progress.import.") + suffix)
        case .save(let trigger):
            if trigger == .publish { return appText("progress.publish." + suffix) }
            let kind = appText("redmine.periodic-kind." + trigger.rawValue)
            return appText("progress.save." + suffix, kind)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(restoreDisplayText(progress.site)).lineLimit(1).truncationMode(.middle)
            }
            if let plan = progress.plan {
                HStack {
                    Text(appText("restore.number", String(progress.number), String(plan.count))).fixedSize()
                    ProgressView(value: progress.fraction).accessibilityLabel(appText("restore.steps"))
                }
            }
            if let end = progress.end {
                if progress.needsAttention {
                    Label(stepLabel(progress.current), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).fontWeight(.medium)
                    Text(progress.failureDetail ?? progress.errorSummary ?? progress.causeLabel).lineLimit(2)
                }
                elapsed(end)
            } else {
                BackupStepProgress(progress: progress, title: stepLabel(progress.current))
                TimelineView(.periodic(from: progress.start, by: 1)) { context in elapsed(context.date) }
            }
            Divider()
            if embedded {
                content
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) { content }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled).id("steps")
                    }
                    .onChange(of: expanded) { _ in reader.scrollTo("steps", anchor: .top) }
                    .onChange(of: progress.needsAttention) { if $0 { reader.scrollTo("steps", anchor: .top) } }
                }
                Divider()
            }
            WrappingRow(spacing: 8) {
                Button(appText(expanded ? "progress.hide" : "restore.details")) { expanded.toggle() }
                    .accessibilityValue(appText(expanded ? "dashboardView.expanded" : "dashboardView.collapsed"))
                if let log = locations.first(where: { $0.pathExtension == "log" }) {
                    Button(appText("progress.openLog")) { NSWorkspace.shared.open(log) }
                }
                if let recover { Button(appText("redmine.recover"), action: recover) }
                if progress.succeeded {
                    if let backup { Button(appText("redmine.save"), action: backup) }
                    if let start { Button(appText("redmine.start"), action: start) }
                    if let open { Button(appText("dashboardView.open-site"), action: open) }
                }
                if progress.end != nil && !embedded && showsClose {
                    Button(appText("dashboardPanels.close"), action: close)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var content: some View {
        if let detail = progress.failureDetail, !expanded && detail != progress.causeLabel {
            field("progress.cause", detail)
        }
        if expanded {
            details.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        }
        if case .save = progress.operation, progress.needsAttention { saveWarning }
        if progress.end != nil {
            if case .hyperV(let checkOnly) = progress.operation { importResult(checkOnly: checkOnly) }
            if progress.operation == .restore { result }
        }
        extraDetails
        ForEach(progress.steps, id: \.self) { step in
            let state = progress.state(step)
            let label = appText("restore.state." + state.rawValue)
            HStack {
                Image(systemName: icon(state)).frame(width: 16)
                Text(stepLabel(step))
                Spacer()
                Text(label).font(.callout)
            }
            .fontWeight(state == .running || state == .failed ? .semibold : .regular)
            .foregroundStyle(color(state))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(stepLabel(step) + Localization.listSeparator + label))
        }
    }

    @ViewBuilder private var saveWarning: some View {
        field("progress.cause", progress.causeLabel)
        field("progress.recovery", progress.recoveryLabel)
        field("progress.next", progress.nextAction)
    }

    private func field(_ key: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(appText(key)).fontWeight(.semibold)
            Text(restoreDisplayText(text)).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func importResult(checkOnly: Bool) -> some View {
        if let source = progress.sourceFolder {
            LabeledContent(appText("progress.source"), value: restoreDisplayText(source))
        }
        if progress.failure != nil {
            field("progress.cause", progress.causeLabel)
            let state = progress.importState ?? .unknown
            field("progress.destination", appText("progress.importState." + state.rawValue))
            field("progress.next", appText("progress.importNext." + state.rawValue))
            if let record = locations.first {
                field("restore.records", record.path)
            }
        } else if !checkOnly {
            Label(appText("progress.verified"), systemImage: "checkmark.circle")
            LabeledContent(appText("redmine.service-status"), value: service)
            field("progress.next", appText("progress.startImported"))
        }
    }

    @ViewBuilder private var result: some View {
        if let failure = progress.failure {
            if let summary = progress.errorSummary { Text(summary) }
            if let recovery = progress.recovery {
                Text(recovery.summary(required: recoveryRequired)).fontWeight(.medium)
                LabeledContent(appText("redmine.service-status"), value: service)
            } else {
                Text(appText("restore.outcome." + failure.rawValue))
            }
        } else {
            if let backup = progress.backupLabel { LabeledContent(appText("restore.backup"), value: backup) }
            LabeledContent(appText("redmine.service-status"), value: service)
            ForEach(progress.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle").font(.callout)
            }
        }
    }

    private func elapsed(_ now: Date) -> some View {
        HStack {
            Text(appText(progress.end == nil ? "restore.elapsed" : "restore.total", RestoreProgress.elapsed(now.timeIntervalSince(progress.start))))
            Spacer()
            if progress.end == nil, let timing = progress.timings[progress.current] {
                Text(appText("restore.stepElapsed", RestoreProgress.elapsed(now.timeIntervalSince(timing.start))))
            }
        }.monospacedDigit().font(.callout)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reason = progress.failureDetail { field("restore.reason", reason) }
            if let run = progress.run {
                field("progress.id", run.id.uuidString)
                if let cleanup = progress.cleanupLabel {
                    field("restore.step.cleanUp", cleanup)
                }
            }
            LabeledContent(appText("restore.started"), value: progress.start.formatted(.dateTime.year().month().day().hour().minute().second().locale(AppLocalization.locale)))
            ForEach(progress.steps, id: \.self) { step in
                if let time = progress.timings[step] {
                    LabeledContent(stepLabel(step), value: [time.start, time.finish].compactMap { $0 }
                        .map { $0.formatted(.dateTime.hour().minute().second().locale(AppLocalization.locale)) }.joined(separator: " – "))
                }
            }
            if let summary = progress.errorSummary { LabeledContent(appText("restore.reason"), value: summary) }
            if !locations.isEmpty {
                Text(appText("restore.records")).fontWeight(.medium)
                ForEach(locations, id: \.self) { file in
                    HStack {
                        Text(verbatim: restoreDisplayText(file.path))
                        Spacer()
                        Button(appText("restore.showInFinder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        }.fixedSize()
                    }
                }
            }
        }.padding(.top, 6)
    }

    private func stepLabel(_ step: RestoreStep) -> String { appText("restore.step." + step.rawValue) }

    private func icon(_ state: RestoreProgress.State) -> String {
        switch state {
        case .done: "checkmark"
        case .running: "play.fill"
        case .pending: "circle"
        case .failed: "xmark"
        }
    }

    private func color(_ state: RestoreProgress.State) -> Color {
        switch state {
        case .done: .primary
        case .running: .accentColor
        case .pending: .secondary
        case .failed: .red
        }
    }
}

private struct BackupStepProgress: View {
    let progress: RestoreProgress
    let title: String

    var body: some View {
        Text(title).font(.headline)
        if progress.current == .inspectFolder {
            Text(appText("progress.reading")).font(.callout)
        }
        if let detail = progress.detail, detail != .readSource {
            Text(appText("restore.detail." + detail.rawValue)).font(.callout)
        }
        if let amount = progress.amount, amount.total > 0 {
            ProgressView(value: Double(amount.completed), total: Double(amount.total))
                .accessibilityLabel(title)
            Text(amountLabel(amount)).monospacedDigit().font(.callout)
        } else {
            ProgressView().progressViewStyle(.linear).accessibilityLabel(title)
            Text(appText("restore.wait")).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func amountLabel(_ amount: RestoreEvent.Amount) -> String {
        if amount.unit == .items {
            return appText("restore.items", amount.completed.formatted(), amount.total.formatted())
        }
        func bytes(_ value: UInt64) -> String {
            Int64(value).formatted(.byteCount(style: .file).locale(AppLocalization.locale))
        }
        return appText("restore.bytes", bytes(amount.completed), bytes(amount.total))
    }
}

struct GenerationVerificationSheet: View {
    @ObservedObject var model: DashboardModel
    let site: String
    let creationID: UUID
    let known: [RedmineGenerationCopy: RedmineGeneration]
    let cleanup: [RedmineGenerationCopy: String]
    let close: () -> Void
    @State private var listing: RedmineGenerationListing?
    @State private var failed = false
    @State private var selected: RedmineGenerationCopy?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(appText("redmine.verify") + " · " + site).font(.headline)
                Spacer()
                if model.verificationProgress != nil {
                    Button(appText("redmine.import.cancel"), action: model.cancelVerification)
                } else {
                    Button(appText("dashboardPanels.close"), action: close).keyboardShortcut(.cancelAction)
                }
            }
            if let progress = model.verificationProgress {
                if let selected { Text("\(selected.source.label) · \(selected.generation)") }
                RestoreProgressView(progress: progress, service: "", close: {})
            } else if let report = model.verificationResult {
                ScrollView {
                    Text(verbatim: restoreDisplayText(report.summary)).textSelection(.enabled).lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(appText("redmine.verify.back"), action: model.clearVerification)
            } else if let listing {
                Text(appText(listing.copies.isEmpty ? "redmine.verify.empty" : "redmine.verify.choose"))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(listing.unreadable, id: \.self) { source in
                            Label(appText("redmine.verify.unreadable", source.label), systemImage: "exclamationmark.triangle")
                        }
                        ForEach(listing.copies, id: \.self) { copy in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(copy.source.label).fontWeight(.medium)
                                    if let label = cleanup[copy] {
                                        Text(label)
                                    } else if let generation = known[copy] {
                                        Text(AppLocalization.date(generation.createdAt))
                                    } else {
                                        Label(appText("redmine.verify.review"), systemImage: "exclamationmark.triangle")
                                    }
                                    Text(copy.generation.uuidString).font(.callout.monospaced()).textSelection(.enabled)
                                }
                                Spacer()
                                Button(appText("redmine.verify")) {
                                    selected = copy
                                    model.verifyGeneration(copy, site: site, creationID: creationID)
                                }.disabled(model.busy)
                            }
                            Divider()
                        }
                    }
                }
            } else if failed {
                Text(appText("redmine.verify.unreadable", site))
                Spacer()
            } else {
                ProgressView()
                Spacer()
            }
        }
        .padding(20).frame(width: 660, height: 435)
        .interactiveDismissDisabled(model.verificationProgress != nil)
        .task {
            do { listing = try await model.generationCopies(site, creationID: creationID) }
            catch { failed = true }
        }
    }
}
