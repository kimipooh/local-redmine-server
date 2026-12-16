import AppKit
import LocalWebCore
import SwiftUI

struct DashboardView: View {
    @State private var confirmingLatest = false
    @ObservedObject var model: DashboardModel
    @State private var showsAllPHP: Bool
    private let expandsUnavailableDatabaseSites: Bool
    @State private var softwareWindow: NSWindow?
    @State private var upperContentHeight: CGFloat?

    init(model: DashboardModel, showsAllPHP: Bool = false, expandsUnavailableDatabaseSites: Bool = false) {
        self.model = model
        self.expandsUnavailableDatabaseSites = expandsUnavailableDatabaseSites
        _showsAllPHP = State(initialValue: showsAllPHP)
    }

    private var mode: StackMode { model.launchMode }
    private var php: String? { model.requestedPHP ?? model.status?.php ?? model.availablePHP.last?.series }

    var body: some View {
        GeometryReader { geometry in
            dashboard(height: geometry.size.height)
        }
        .frame(minWidth: 800, minHeight: 520)
        .sheet(item: branchSheet) { request in
            BranchGenerationPanel(model: model, id: request.id)
        }
        .sheet(item: $model.panel) { item in
            switch item {
            case .databaseAdminSettings where model.stack.redmineOnly:
                DashboardPanel(title: appText("redmine.open-database-admin"), close: { model.panel = nil }) {
                    DatabaseAdminPanel(model: model, expandsUnavailableSites: false)
                    if model.databaseAdminTarget != "stack" {
                        Divider()
                        DatabaseAdminSettings(model: model).id(model.databaseAdminSelection)
                    }
                }
            case .settings, .databaseAdminSettings:
                SettingsView(model: model, chooseSharedRoot: chooseSharedRoot, focusDatabaseAdmin: item == .databaseAdminSettings)
            case .createSite:
                if model.stack.redmineOnly {
                    if let progress = model.restoreProgress, progress.importing {
                        RestoreProgressPanel(model: model, progress: progress, inSheet: true)
                            .frame(width: 660, height: 435)
                            .interactiveDismissDisabled()
                            .sheet(isPresented: Binding(
                                get: { model.alertText != nil && model.quitState == .idle },
                                set: { if !$0 { model.alertText = nil } }
                            )) { errorPanel }
                    } else {
                        RedmineCreationPanel(model: model, close: { model.panel = nil })
                    }
                } else if let shared = model.configuration?.sharedRoot {
                    SiteCreationPanel(model: model, htdocs: shared.appending(path: "htdocs"), close: { model.panel = nil })
                }
            case .importMAMP where model.stack.redmineOnly:
                EmptyView()
            case .importMAMP:
                MAMPImportPanel(model: model, close: { model.panel = nil })
                    .interactiveDismissDisabled(model.mampImportStage != nil)
            case .diagnostics:
                DashboardPanel(title: appText("dashboardView.diagnostics-2"), close: { model.panel = nil }) {
                    if model.diagnostics.isEmpty, model.operation != nil { ProgressView(appText("dashboardView.running-diagnostics")) }
                    Text(model.diagnostics.joined(separator: "\n")).textSelection(.enabled)
                }
            }
        }
        .sheet(item: $model.adoptionReview) { plan in
            DashboardPanel(title: appText("dashboardView.adopt-local-data"), close: { model.adoptionReview = nil }) {
                Text(appText("dashboardView.this-will-adopt-database", String(describing: plan.id), String(describing: plan.database), String(describing: LocalAdoptionPlan.warning)))
                Button(appText("dashboardView.confirm-adopt")) { model.adopt(plan) }
            }
        }
        .sheet(item: $model.resumeReview) { plan in
            DashboardPanel(title: appText("dashboardView.interrupted-deletion-2"), close: { model.resumeReview = nil }) {
                if let blocked = plan.blocked {
                    Text(blocked)
                } else {
                    Text(appText("dashboardView.this-will-finish-deleting-creation-id", String(describing: plan.id), String(describing: plan.creationId)))
                    Button(appText("dashboardView.finish-deletion")) { model.resumeDeletion(plan) }
                }
                Text(appText("dashboardView.discard-deletion-record-detail"))
                Button(appText("dashboardView.discard-deletion-record")) { model.discardDeletionRecord(plan) }
            }
        }
        .sheet(item: $model.archiveReview) { plan in
            DashboardPanel(title: appText("dashboardView.archive-local-data-this-mac"), close: { model.archiveReview = nil }) {
                if !plan.preservesLocalData { Text(appText("dashboardView.local-state-connection-settings-pending-dumps-will", String(describing: plan.id))) }
                if let db = plan.database { Text(appText("dashboardView.database-will-be-dumped-verified-then-database", String(describing: db))) }
                if let reason = plan.retainedReason { Text(reason) }
                Button(appText("dashboardView.archive")) { model.archive(plan) }
            }
        }
        .sheet(item: $model.deleteReview) { review in
            SiteDeletionPanel(review: review, model: model)
        }
        .sheet(item: $model.connectionInfo) { info in
            SiteConnectionPanel(info: info, close: { model.connectionInfo = nil })
        }
        .sheet(item: $model.redmineDaemonExport) { export in
            DashboardPanel(title: appText("redmine.export-daemon"), close: { model.redmineDaemonExport = nil }) {
                Text(appText("redmine.daemon-explanation"))
                Text(export.installation).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Button(appText("redmine.copy-daemon-installation")) { DashboardModel.copyRedmineText(export.installation) }
                Divider()
                Text(export.removal).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Button(appText("redmine.copy-daemon-removal")) { DashboardModel.copyRedmineText(export.removal) }
            }
        }
        .sheet(item: $model.log) { log in
            DashboardPanel(title: appText("dashboardView.logs", String(describing: serviceName(log.id))), close: { model.log = nil }) {
                Text(log.text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
        }
        .sheet(isPresented: Binding(
            get: {
                if model.restoreProgress != nil && model.quitState != .idle { return false }
                if model.panel == .createSite && model.restoreProgress?.importing == true { return false }
                return model.alertText != nil
            }, set: { if !$0 { model.alertText = nil } }
        )) { errorPanel }
    }

    private var errorPanel: some View {
        DashboardPanel(title: appText("dashboardView.cannot-complete-operation"), close: { model.alertText = nil }) {
            Text(verbatim: model.alertText ?? "").textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var branchSheet: Binding<DashboardModel.BranchDialog?> {
        let id = model.branchDialog?.id
        return Binding(get: { model.branchDialog }, set: { request in
            if request == nil, let id { model.closeBranchDialog(id) }
        })
    }

    private func dashboard(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            header
            Divider()
            quitProgress
            if model.stack.redmineOnly, model.quitState != .idle, model.quitWaitingFor != nil || model.hyperVProgress != nil || !model.redmineQuitSites.isEmpty {
                if let active = activeQuitProgress {
                    RestoreProgressView(progress: active, service: "", locations: active.records(in: model.stack.home),
                                        extraDetails: AnyView(quitResults), close: {}, showsClose: false)
                        .id(active.id).padding(14)
                } else {
                    ScrollView { quitResults.padding(16) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let progress = model.restoreProgress, !progress.importing || model.panel != .createSite {
                if let configuration = model.configuration {
                    HSplitView {
                        siteList(configuration.sites).frame(minWidth: 300, idealWidth: 355)
                        RestoreProgressPanel(model: model, progress: progress)
                            .id(progress.id).frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    RestoreProgressPanel(model: model, progress: progress)
                }
            } else if let configuration = model.configuration, model.stack.redmineOnly {
                warnings
                if configuration.dataFolder != .ready {
                    Label(appText("folder." + configuration.dataFolder.rawValue), systemImage: "exclamationmark.triangle")
                        .font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                }
                HSplitView {
                    siteList(configuration.sites).frame(minWidth: 300, idealWidth: 355)
                    if let site = model.selectedSite {
                        RedminePanel(site: site, model: model)
                            .id(site.redmineCreationID?.uuidString.appending(configuration.dataFolder.rawValue))
                            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text(Localization.selectSite).foregroundStyle(.secondary)
                            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .accessibilityIdentifier("dashboard-sites")
            } else if let configuration = model.configuration {
                GeometryReader { middle in
                    let available = max(0, middle.size.height - 1)
                    let upperLimit = max(0, available - height / 2)
                    let upperHeight = min(upperContentHeight ?? upperLimit, upperLimit)
                    VStack(spacing: 0) {
                        upperScroll.frame(height: upperHeight)
                        Divider().frame(height: 1)
                        HSplitView {
                            siteList(configuration.sites).frame(minWidth: 380, idealWidth: 465)
                            if let site = model.selectedSite {
                                siteDetail(site).id(site.id).frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                Text(Localization.selectSite).foregroundStyle(.secondary)
                                    .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }.frame(height: available - upperHeight).clipped()
                            .accessibilityIdentifier("dashboard-sites")
                    }
                }
            } else {
                if model.stack.redmineOnly { warnings } else { upperScroll }
                Divider()
                VStack(spacing: 12) {
                    Text(appText("dashboardView.set-data-folder-this-mac")).font(.headline)
                    Text(LocalizedStringKey(appText("dashboardView.cli-use-init-shared-root-dir-specify"))).font(.callout)
                    if model.stack.redmineOnly {
                        Button(appText("folder.thisMac"), action: model.useThisMac).disabled(model.busy)
                        Text(restoreDisplayText(model.stack.singleMacFolder.path)).font(.callout).textSelection(.enabled)
                    }
                    Button(appText("dashboardView.choose-data-folder"), action: chooseSharedRoot).disabled(model.busy)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                if model.quitState == .idle, let site = model.scheduledSaveSite {
                    Text(appText("progress.waitPeriodic", site)).lineLimit(1)
                } else if model.quitState == .idle, let operation = model.operation {
                    ProgressView().controlSize(.small)
                    Text(operation).lineLimit(1)
                } else if let message = model.message {
                    Label(message.components(separatedBy: .newlines).first ?? message,
                          systemImage: model.messageNeedsAttention ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .symbolRenderingMode(.multicolor).lineLimit(1)
                    Button(appText("databaseAdmin.details")) { model.log = .init(id: "result", text: message) }
                        .fixedSize()
                } else if model.configuration?.sites.contains(where: { $0.kind != .redmine && $0.usesDatabase }) == true {
                    Text(Localization.syncReminder).lineLimit(1)
                }
                Spacer()
            }.foregroundStyle(.secondary).font(.callout)
                .padding(.horizontal, 16).frame(minHeight: 36)
        }
    }

    private var upperScroll: some View {
        ScrollView {
            VStack(spacing: 0) {
                services
                if let configuration = model.configuration {
                    Divider()
                    controls(configuration)
                }
                Divider()
                warnings
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.height
            } action: { height in
                upperContentHeight = height
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Local Redmine Server").font(.title2.bold())
            Spacer()
            if !model.stack.redmineOnly {
                Button(appText("dashboardView.redetect-php"), action: model.reloadPHP).disabled(model.busy).fixedSize()
            }
            Button(appText("dashboardView.check-required-software"), action: showSoftware).disabled(model.busy).fixedSize()
            Button(appText("application.help")) { model.showHelp() }
                .disabled(model.quitState != .idle).fixedSize()
            Button(appText("dashboardView.diagnostics")) {
                model.panel = .diagnostics
                model.readDiagnostics()
            }.disabled(model.busy)
            Button(appText("dashboardView.settings"), action: model.openSettings).disabled(model.busy)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    @ViewBuilder
    private var quitProgress: some View {
        if model.quitProgressLabel != nil || !model.redmineQuitSites.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let progress = model.quitProgressLabel {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(progress)
                        Spacer()
                        if model.canCancelQuitSave {
                            let cancel = model.quitState == .waitingToStop ? "redmine.quit-cancel"
                                : (model.hyperVProgress == nil ? "progress.cancelSave" : "progress.cancelImport")
                            Button(appText(model.cancellingSave ? "progress.cancelling" : cancel),
                                   action: model.cancelQuitSave)
                                .disabled(model.cancellingSave).fixedSize()
                        }
                    }
                }
                if model.stack.redmineOnly {
                    Text(appText("redmine.quit-service-note")).foregroundStyle(.secondary)
                    if let id = model.quitWaitingFor, let progress = model.saves[id] {
                        Text(appText(progress.operation == .save(.periodic) ? "progress.waitPeriodic" : "progress.waitSave", id))
                    }
                }
            }
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background {
                if model.quitState == .preparing {
                    QuitPreparationFrame(drawn: model.recordQuitPreparationFrame)
                        .accessibilityHidden(true)
                }
            }
            Divider()
        }
    }

    private var activeQuitProgress: RestoreProgress? {
        if let progress = model.hyperVProgress { return progress }
        if let id = model.quitWaitingFor, let progress = model.saves[id] { return progress }
        return model.redmineQuitSites.compactMap { model.saves[$0.id] }
            .first { $0.operation == .save(.quit) && $0.end == nil }
    }

    private var quitResults: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.redmineQuitSites) { site in
                if let progress = model.saves[site.id], progress.operation == .save(.quit) {
                    if let end = progress.end {
                        DisclosureGroup(site.name + " · " + RestoreProgress.elapsed(end.timeIntervalSince(progress.start))) {
                            quitSteps(progress)
                        }
                        Text(restoreDisplayText(site.summary)).font(.callout)
                    }
                } else {
                    Text(site.name + " · " + restoreDisplayText(site.summary))
                }
            }
        }
    }

    private func quitSteps(_ progress: RestoreProgress) -> some View {
        RestoreProgressView(progress: progress, service: "", locations: progress.records(in: model.stack.home),
                            embedded: true, close: {}).id(progress.id)
    }

    @ViewBuilder
    private var warnings: some View {
        if let warning = model.environmentWarning {
            Text(warning).foregroundStyle(.orange).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            Divider()
        }
        if let configuration = model.configuration {
            ForEach(configuration.sites) { site in
                if let failure = site.saveFailure {
                    HStack {
                        ScrollView { DatabaseAdminText("\(site.name) (\(site.id)) — \(failure)") }
                            .frame(maxHeight: 72).foregroundStyle(.secondary)
                        Button(appText("dashboardView.save-error-log")) {
                            model.log = .init(id: "save", text: "\(site.name) (\(site.id))\n\(failure)")
                        }
                    }
                }
            }
            ForEach(configuration.recoveryProblems, id: \.self) { Text($0).textSelection(.enabled) }
            ForEach(configuration.interruptedRestores, id: \.self) { id in
                HStack {
                    Text(appText("dashboardView.interrupted-restore", String(describing: id)))
                    Button(appText("dashboardView.resume-restore")) { model.resumeRestore(id) }.disabled(model.busy)
                    Button(appText("dashboardView.archive-local-data")) { model.reviewArchive(id) }.disabled(model.busy)
                }
            }
            ForEach(configuration.interruptedDeletions, id: \.self) { id in
                HStack {
                    Text(appText("dashboardView.interrupted-deletion", String(describing: id)))
                    Button(appText("dashboardView.finish-deletion")) { model.reviewResume(id) }.disabled(model.busy)
                }
            }
        }
    }

    private func controls(_ configuration: DashboardConfiguration) -> some View {
        HStack(alignment: .top, spacing: 0) {
            launchControls(configuration)
            Divider()
            DatabaseAdminPanel(model: model, expandsUnavailableSites: expandsUnavailableDatabaseSites).frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func launchControls(_ configuration: DashboardConfiguration) -> some View {
        let selectedSite = model.regularLaunchSite
        let running = model.status?.services.filter {
            (model.serviceTransitions[$0.service] ?? $0.state) == .running
        }.map { serviceName($0.service) }
        return VStack(alignment: .leading, spacing: 4) {
            WrappingRow(spacing: 6) {
                Text(appText("dashboardView.regular-stack-controls")).font(.subheadline.bold())
                    .accessibilityAddTraits(.isHeader)
                Picker(appText("dashboardView.startup-mode"), selection: Binding(get: { model.launchChoice.redmine ? nil : Optional(mode) }, set: model.selectLaunchMethod)) {
                    ForEach(StackMode.allCases, id: \.self) { mode in
                        Text(modeName(mode)).tag(Optional(mode))
                    }
                    Text("Redmine").tag(nil as StackMode?)
                }.fixedSize()
                if model.launchChoice.redmine {
                    redmineLaunchControls
                } else {
                    if mode == .apachePHP {
                        Picker(appText("dashboardView.php-series"), selection: Binding(get: { php }, set: { model.requestedPHP = $0 })) {
                            if let php, !model.availablePHP.contains(where: { $0.series == php }) {
                                Text(appText("dashboardView.unavailable", String(describing: php))).tag(Optional(php))
                            } else if php == nil {
                                Text(appText("dashboardView.no-php-fpm-available")).tag(nil as String?)
                            }
                            ForEach(model.availablePHP, id: \.series) { installation in
                                Text(installation.series).tag(Optional(installation.series))
                            }
                        }.fixedSize()
                    }
                    Button(model.regularStartLabel) {
                        if mode == .site {
                            if let selectedSite { model.start(selectedSite.id) }
                        } else {
                            model.startHtdocs(php: mode == .apachePHP ? php : nil)
                        }
                    }.disabled(mode == .site ? selectedSite.map { !model.canStart($0) } ?? true
                               : mode == .apachePHP && !model.availablePHP.contains { $0.series == php })
                    if let site = model.selectedRedmineStopSite {
                        Button(RedmineServicePresentation.stopLabel(site: site.name, retrying: model.redmineServiceState(site) == .stopFailed)) {
                            model.stopSelectedRedmine(site)
                        }.disabled(!model.canControlRedmine(site, action: .stop))
                    }
                    Button(appText("dashboardView.stop-regular-stack"), action: model.stop)
                        .help(appText("redmine.stack-stop-explanation"))
                }
            }.disabled(model.busy)
            Text(model.launchChoice.redmine ? appText("redmine.regular-stack-state", ServicePresentation.runningSummary(running))
                 : ServicePresentation.runningSummary(running))
            if !model.launchChoice.redmine && mode != .site {
                Text(verbatim: appText("dashboardView.example-url-http-localhost", String(describing: String(configuration.sitePort)))).textSelection(.enabled)
                Text(appText("dashboardView.open-folder-that-uses-database-choose-site"))
            }
        }
        .font(.callout).controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var redmineLaunchControls: some View {
        Picker(appText("redmine.launch-target"), selection: Binding(get: { model.launchChoice.target }, set: {
            if let identity = $0 { model.selectLaunchTarget(identity) }
        })) {
            Text(appText("redmine.choose-site")).tag(nil as DatabaseAdminTargetIdentity?).disabled(true)
            if let target = model.launchChoice.target, model.launchSite == nil {
                Text(appText("databaseAdmin.unavailable-target", "\(model.launchChoice.name ?? "") (\(target.id))"))
                    .tag(Optional(target)).disabled(true)
            }
            ForEach(model.databaseAdminSites, id: \.identity) { site in
                Text("\(site.name) (\(site.identity.id.dropFirst(8)))").tag(Optional(site.identity))
            }
        }
        .labelsHidden()
        ForEach([RedmineControl.start, .stop], id: \.self) { action in
            let control = model.redmineLaunchAction(action)
            Button {
                if let target = control.target { model.controlLaunchSite(action, expectedTarget: target) }
            } label: {
                Text(control.label).font(.caption)
            }
            .disabled(!control.enabled)
        }
    }

    private func modeName(_ mode: StackMode) -> String {
        switch mode {
        case .site: appText("dashboardView.site")
        case .apache: appText("dashboardView.apache-only")
        case .apachePHP: appText("dashboard.mode.apachePHP")
        }
    }

    private var services: some View {
        let groups = model.serviceGroups
        let crowded = groups.php.count > 3
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                serviceGroup("dashboardView.services-web", tiles: groups.web)
                serviceGroup("dashboardView.services-database", tiles: groups.database)
                VStack(alignment: .leading, spacing: 3) {
                    serviceHeading("dashboardView.services-php")
                    if crowded {
                        Button {
                            showsAllPHP.toggle()
                        } label: {
                            Label(appText("dashboardView.php-fpm-series-running",
                                          String(groups.php.count), String(groups.php.filter(\.running).count)),
                                  systemImage: showsAllPHP ? "chevron.down" : "chevron.right")
                        }
                        .accessibilityValue(showsAllPHP ? appText("dashboardView.expanded") : appText("dashboardView.collapsed"))
                    }
                    if !crowded || showsAllPHP { serviceTiles(groups.php) }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            if let error = model.statusError {
                Text(model.status == nil ? error : appText("dashboardView.showing-previous-result", error))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).help(error)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(appText("dashboardView.services")))
    }

    private func serviceHeading(_ key: String) -> some View {
        Text(appText(key)).font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
    }

    private func serviceGroup(_ key: String, tiles: [DashboardServiceGroups.Tile]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            serviceHeading(key)
            serviceTiles(tiles)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func serviceTiles(_ tiles: [DashboardServiceGroups.Tile]) -> some View {
        ForEach(tiles) { tile in
            ServiceTile(tile: tile, model: model)
        }
    }

    private func siteList(_ sites: [DashboardSite]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appText("dashboardView.sites")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appText("redmine.reload-sites"), action: model.reloadSites).disabled(model.busy)
                if !model.stack.redmineOnly {
                    Button(appText("dashboardView.import-from-mamp")) {
                        model.resetMAMPImport()
                        model.panel = .importMAMP
                    }.disabled(model.busy)
                }
                Button(appText("dashboardView.add-site")) { model.panel = .createSite }
                    .disabled(model.busy || model.configuration?.dataFolder != .ready)
            }.padding(.horizontal, 16).padding(.top, 12)
            List(sites, selection: Binding(get: { model.selected }, set: { id in
                if id != model.selected { model.selectSite(id) }
            })) { site in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(site.name).font(.headline)
                        Spacer()
                        if site.kind == .redmine {
                            if let progress = model.saveProgress(site), progress.end == nil {
                                Label(appText("progress.saving"), systemImage: "arrow.triangle.2.circlepath")
                                    .font(.callout).foregroundStyle(Color.accentColor)
                            } else if model.saveProgress(site)?.needsAttention == true {
                                Label(appText("progress.warning"), systemImage: "exclamationmark.triangle.fill")
                                    .font(.callout).foregroundStyle(.orange)
                            } else if let failure = model.periodicFailure(site) {
                                let warning = appText("redmine.run.warning") + " " + RedmineRunPresentation.guidance(failure)
                                Label(appText("redmine.periodic-kind.periodic"), systemImage: "exclamationmark.triangle.fill")
                                    .font(.callout).foregroundStyle(.orange)
                                    .help(warning).accessibilityLabel(warning)
                            } else if let backup = model.redmineBackupTimes[site.id],
                                      backup.creationID == site.redmineCreationID, backup.hasCurrentFailure {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .help(backup.failure ?? "").accessibilityLabel(backup.failure ?? "")
                            }
                            if !model.stack.redmineOnly {
                                Text(model.redmineStatusLabel(site)).multilineTextAlignment(.trailing)
                            }
                        } else {
                            Text(SitePresentation.publication(published: site.published, apache: model.apache?.state,
                                                              error: model.siteError(site)))
                        }
                    }
                    if site.kind == .redmine && model.stack.redmineOnly {
                        Text(site.id).font(.callout).foregroundStyle(.secondary)
                        if site.registrationMismatch && model.configuration?.dataFolder != .mismatch {
                            Text(appText("folder.mismatch")).font(.callout).foregroundStyle(.orange)
                        }
                        RedmineStateLine(site: site, model: model)
                    } else if site.kind != .redmine {
                        Text(site.url.absoluteString).font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Text(site.php == nil ? appText("dashboardView.static-site") : appText("dashboardView.actual-php", model.siteStatus(site)?.version ?? appText("dashboardView.unverified")))
                            Spacer()
                            Text(model.generationLabels(site).joined(separator: " ／ "))
                        }.font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .tag(site.id)
            }.listStyle(.inset)
        }
    }

    @ViewBuilder
    private func siteDetail(_ site: DashboardSite) -> some View {
        if site.kind == .redmine { RedminePanel(site: site, model: model).id(site.redmineCreationID) }
        else { detail(site) }
    }

    private func detail(_ site: DashboardSite) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(site.name).font(.title2.bold())
                        Spacer()
                        Text(site.usesDatabase ? appText("dashboardView.uses-database") : appText("dashboardView.no-database"))
                            .font(.callout).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(site.url.absoluteString).textSelection(.enabled).foregroundStyle(.secondary)
                }
                if let error = model.siteError(site) { Label(error, systemImage: "exclamationmark.triangle") }
                if model.siteStatus(site)?.pageCheckPending == true {
                    Text(appText("dashboardView.checking-page")).foregroundStyle(.secondary)
                }
                if let series = site.php {
                    phpPicker(site, series: series)
                        .disabled(mode != .site)
                }
                WrappingRow(spacing: 8) {
                    if mode == .site {
                        Button(site.published && model.apache?.state == .running ? appText("dashboardView.reapply-settings") : appText("dashboardView.start")) {
                            model.start(site.id)
                        }.disabled(!model.canStart(site))
                        Button(appText("dashboardView.stop-save")) { model.save(site.id) }
                            .disabled(model.busy || (!site.published && !site.usesDatabase))
                    }
                    Button(appText("dashboardView.open-site")) { NSWorkspace.shared.open(site.url) }
                        .disabled(!site.published || model.apache?.state != .running || model.busy)
                    Menu(appText("dashboardView.logs-2")) {
                        Button("Apache") { model.showLog("apache") }
                        if let series = site.php {
                            Button("PHP-FPM \(series)") { model.showLog("php-fpm-\(series)") }
                        }
                        if site.usesDatabase { Button("MariaDB") { model.showLog("mariadb") } }
                    }.disabled(model.busy)
                }
                branchDetails(site)
                if site.usesDatabase {
                    Button(appText("dashboardView.connection-details")) { model.showConnection(site.id) }.disabled(model.busy)
                }
                if let info = site.generations { generations(info, site: site) }
                Divider()
                if site.canAdoptLocalData {
                    Button(appText("dashboardView.adopt-local-data-2")) { model.reviewAdoption(site.id) }.disabled(model.busy)
                }
                if site.canArchiveLocalData {
                    Button(appText("dashboardView.archive-local-data")) { model.reviewArchive(site.id) }.disabled(model.busy)
                }
                Button(appText("dashboardView.delete-site")) { model.reviewDeletion(site.id) }.disabled(model.busy)
            }.padding(.horizontal, 18).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(appText("dashboardView.restore-selected-generation"), isPresented: Binding(
            get: { model.restore != nil }, set: { if !$0 { model.restore = nil } }
        ), presenting: model.restore) { choice in
            Button(appText("dashboardView.restore"), role: .destructive) { model.restore(site.id, generation: choice.id) }
            Button(appText("application.cancel"), role: .cancel) {}
        } message: { _ in
            Text(appText("dashboardView.site-will-stop-selected-generation-will-replace"))
        }
    }

    @ViewBuilder
    private func branchDetails(_ site: DashboardSite) -> some View {
        if let reason = model.selectedBranchReason {
            Text(reason).foregroundStyle(.secondary)
        }
        if model.selectedCanChooseBranch {
            Button(appText("dashboardView.choose-branch")) { model.openBranchDialog(site.id) }
                .disabled(model.busy)
        }
        if let error = model.selectedBranchError {
            Label(error, systemImage: "exclamationmark.triangle")
            Text(appText("dashboardView.branch-retry")).foregroundStyle(.secondary)
            Button(appText("dashboardView.recheck-generations"), action: model.recheckGenerations)
                .disabled(model.busy)
        }
        if let adopted = model.selectedAdoptedBranch {
            Text(appText("dashboardView.branch-adopted",
                         AppLocalization.date(adopted.createdAt), adopted.host, adopted.id))
                .textSelection(.enabled)
            if let backup = model.selectedBranchBackup {
                Text(appText("dashboardModel.archive-location", backup.path)).textSelection(.enabled)
            }
        }
    }

    private func phpPicker(_ site: DashboardSite, series: String) -> some View {
        let missing = !model.availablePHP.contains { $0.series == series }
        return VStack(alignment: .leading, spacing: 5) {
            Picker(appText("dashboardView.php-series"), selection: Binding(get: { series }, set: { model.changePHP(site.id, to: $0) })) {
                if missing { Text(appText("dashboardView.php-was-not-found", String(describing: series))).tag(series) }
                ForEach(model.availablePHP, id: \.series) { php in
                    Text(appText("dashboard.php.seriesAndVersion", String(describing: php.series), String(describing: php.version))).tag(php.series)
                }
            }.disabled(model.busy)
            Text(appText("dashboardView.php-detected-through-apache", model.siteStatus(site)?.version ?? appText("dashboardView.unverified")))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func generations(_ info: SiteGenerations, site: DashboardSite) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text(appText("dashboardView.database-generations")).font(.headline)
                Button(appText("dashboardView.save-database")) { model.saveSnapshot(site.id) }.disabled(model.busy).fixedSize()
                Button(appText("dashboardView.recheck-generations"), action: model.recheckGenerations)
                    .disabled(model.busy).fixedSize()
            }
            Text(model.generationLabels(site).joined(separator: " ／ "))
            if let current = info.entries.first(where: { $0.id == info.local }) {
                Text(appText("dashboardView.saved-generation", String(describing: current.id)))
                    .font(.callout).textSelection(.enabled)
                let date = AppLocalization.date(current.createdAt)
                Text(model.isPublished(site) ? appText("dashboardView.saved-site-running", date) : appText("dashboardView.saved", date))
                    .foregroundStyle(.secondary)
            }
            if let reason = info.blocked, !info.branched, info.issues.isEmpty { Text(reason).foregroundStyle(.secondary) }
            if info.unsaved, info.newer, let latest = info.latest {
                if let local = info.entries.first(where: { $0.id == info.local }) {
                    Text(appText("dashboardView.local-generation-details", local.id, AppLocalization.date(local.createdAt), local.host))
                        .textSelection(.enabled)
                }
                Text(appText("dashboardView.latest-generation-details", latest.id, AppLocalization.date(latest.createdAt), latest.host))
                    .textSelection(.enabled)
                if info.canStartFromLatest, let local = info.local {
                    Button(appText("dashboardView.start-from-latest")) { confirmingLatest = true }
                        .disabled(model.busy)
                        .confirmationDialog(appText("dashboardView.start-from-latest"), isPresented: $confirmingLatest) {
                            Button(appText("dashboardView.start-from-latest"), role: .destructive) {
                                model.startFromLatest(site.id, local: local, latest: latest, reviewedHistory: info.fingerprint)
                            }
                            Button(appText("application.cancel"), role: .cancel) {}
                        } message: {
                            Text(appText("dashboardView.start-from-latest-confirmation"))
                        }
                }
            }
            ForEach(Array(((info.branched ? [] : info.issues) + info.uploadWarnings).enumerated()), id: \.offset) { item in
                Text(item.element).foregroundStyle(.secondary)
            }
            if !info.issues.isEmpty { Text(appText("dashboardView.wait-for-sync-and-recheck")) }
            if (info.branched && info.adoptedBranch == nil) || !info.issues.isEmpty || info.unsaved && info.newer {
                Button(appText("dashboardView.save-local-changes")) { model.save(site.id) }
                    .disabled(model.busy || (!info.unsaved && !info.pending))
            }
            ForEach(info.entries) { generation in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(generation.id).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Text(AppLocalization.date(generation.createdAt) + "  " + generation.host).foregroundStyle(.secondary)
                        Text(appText("dashboardView.parent-generation", generation.parent ?? appText("dashboardView.none"))).foregroundStyle(.secondary)
                    }.font(.callout)
                    Spacer()
                    if generation.pruned {
                        Text(appText("retention.pruned")).foregroundStyle(.secondary)
                    } else {
                        Button(appText("dashboardView.restore-2")) { model.restore = generation }
                            .disabled(!model.canRestore(generation, in: info))
                    }
                }.padding(.vertical, 4)
            }
        }
    }

    private func chooseSharedRoot() {
        let picker = NSOpenPanel()
        picker.title = appText("dashboardView.choose-data-folder-2")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = model.configuration?.sharedRoot
        model.choosingSharedRoot = true
        picker.begin { result in
            model.choosingSharedRoot = false
            if result == .OK, let url = picker.url { model.setSharedRoot(url) }
        }
    }

    private func showSoftware() {
        model.checkSoftware(htdocsPHP: model.stack.redmineOnly ? nil : model.requestedPHP ?? model.status?.php ?? (mode == .apachePHP ? php : nil))
        if let softwareWindow {
            softwareWindow.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow()
        window.styleMask = [.titled, .closable]
        window.title = appText("dashboardPanels.required-software")
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SoftwareWindowContent(model: model) { [weak window] in
            window?.close()
        })
        window.setContentSize(NSSize(width: 660, height: 435))
        window.center()
        softwareWindow = window
        window.makeKeyAndOrderFront(nil)
    }
}

private struct SoftwareWindowContent: View {
    @ObservedObject var model: DashboardModel
    let close: () -> Void

    var body: some View {
        let selected = model.adminSoftware.map { status in
            (model.databaseAdminPHP, status.phpOptions.first { $0.series == model.databaseAdminPHP })
        }
        SoftwareCheckPanel(report: model.softwareReport, databaseAdminPHP: selected,
                           checking: model.checkingSoftware, redmineOnly: model.stack.redmineOnly, close: close)
    }
}

struct WrappingRow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x = frame.maxX + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}

private struct ServiceStateLabel: View {
    let text: String
    let icon: String
    let running: Bool

    var body: some View {
        Label(text, systemImage: icon)
            .foregroundStyle(running ? Color.green : Color.secondary)
    }
}

private struct ServiceTile: View {
    let tile: DashboardServiceGroups.Tile
    @ObservedObject var model: DashboardModel
    @State private var showDetails = false

    var body: some View {
        Button { showDetails = true } label: {
            ViewThatFits(in: .horizontal) {
                summaryLine.font(.caption2)
                summaryLine.font(.system(size: 9))
                VStack(alignment: .leading, spacing: 1) {
                    Text(tile.title)
                    ServiceStateLabel(text: tile.state, icon: tile.icon, running: tile.running)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.caption2)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help([tile.title, tile.state].joined(separator: " · "))
        .accessibilityLabel(Text(verbatim: tile.accessibilityLabel))
        .disabled(!tile.hasDetails)
        .popover(isPresented: $showDetails) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(tile.title).font(.headline)
                    Text(tile.state)
                    if let version = tile.version { Text(appText("dashboardView.version", version)) }
                    if let checkedAt = tile.checkedAt {
                        Text(appText("dashboardView.last-checked", AppLocalization.date(checkedAt)))
                    }
                    switch tile.id {
                    case .regular(let service):
                        Text(tile.error ?? appText("dashboardView.no-recent-errors")).textSelection(.enabled)
                        Button(appText("dashboardView.open-logs")) { showDetails = false; model.showLog(service) }
                            .disabled(model.busy)
                    case .redmine(let service):
                        ForEach(tile.sites) { detail in
                            Divider()
                            Text(detail.site.name).font(.subheadline.bold())
                            Text(detail.state)
                            Text(appText("dashboardView.version", detail.version))
                            if let runtime = detail.runtime { Text(runtime) }
                            if let summary = detail.summary { Text(summary) }
                            if let error = detail.error { DatabaseAdminText(error) }
                            if detail.site.redmineCreationID != nil,
                               model.configuration?.sites.contains(where: {
                                   $0.id == detail.id && $0.redmineCreationID == detail.site.redmineCreationID
                               }) == true {
                                Button(appText("dashboardView.open-logs")) { showRedmineLog(detail.id, service) }
                                    .disabled(model.busy)
                                if detail.error != nil {
                                    Button(redmineServiceName(.supervisor)) { showRedmineLog(detail.id, .supervisor) }
                                        .disabled(model.busy)
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }.frame(width: 330, height: 270)
        }
    }

    private var summaryLine: some View {
        HStack(spacing: 4) {
            Text(tile.title)
            ServiceStateLabel(text: tile.state, icon: tile.icon, running: tile.running)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func showRedmineLog(_ id: String, _ service: RedmineLogService) {
        showDetails = false
        model.showRedmineLog(id, service: service)
    }
}

private struct PeriodicScheduleEditor: View {
    @ObservedObject var model: DashboardModel
    @State private var calendar = false
    @State private var time = "02:00"
    @State private var daily = true
    @State private var days: Set<Int> = []
    @State private var seconds = 86400

    private func load(_ schedule: RedmineBackupSchedule) {
        calendar = schedule.calendar != nil
        seconds = schedule.intervalSeconds
        time = schedule.calendar?.time ?? "02:00"
        daily = schedule.calendar?.weekdays.count == 7 || schedule.calendar == nil
        days = daily ? [] : Set(schedule.calendar?.weekdays ?? [])
    }

    var body: some View {
        let schedule = model.redmineSchedule
        let intervals = Set(RedmineBackupSchedule.intervals + [schedule.intervalSeconds]).sorted()
        let draft = Result { try RedmineCalendarRule(time: time, weekdays: daily ? RedmineCalendarRule.daily : Array(days)) }
        let rule = calendar ? try? draft.get() : nil
        VStack(alignment: .leading, spacing: 8) {
            Picker(appText("redmine.periodic-mode"), selection: $calendar) {
                Text(appText("redmine.periodic-interval")).tag(false)
                Text(appText("redmine.periodic-calendar")).tag(true)
            }.pickerStyle(.segmented)
            if calendar {
                TextField(appText("redmine.periodic-time"), text: $time).frame(maxWidth: 240)
                Picker(appText("redmine.periodic-days"), selection: $daily) {
                    Text(appText("redmine.periodic-daily")).tag(true)
                    Text(appText("redmine.periodic-weekdays")).tag(false)
                }.pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                if !daily {
                    HStack {
                        ForEach(RedmineCalendarRule.daily, id: \.self) { day in
                            Toggle(AppLocalization.locale.shortWeekday(day), isOn: Binding(
                                get: { days.contains(day) },
                                set: { if $0 { days.insert(day) } else { days.remove(day) } }))
                        }
                    }
                }
                if case .failure(let error) = draft {
                    Text(error.localizedDescription).foregroundStyle(.red)
                } else if let rule, schedule.enabled {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        LabeledContent(appText("redmine.periodic-next"),
                            value: rule.nextLabel(after: context.date, zone: .current, language: Localization.language) ?? "—")
                    }
                }
            } else {
                Picker(appText("redmine.periodic-interval"), selection: $seconds) {
                    ForEach(intervals, id: \.self) { seconds in
                        Text(RedmineBackupSchedule.intervals.contains(seconds)
                            ? (seconds == 1800 ? appText("redmine.periodic-minutes", "30") : appText("redmine.periodic-hours", String(seconds / 3600)))
                            : appText("redmine.periodic-seconds", String(seconds))).tag(seconds)
                    }
                }
            }
            Button(appText("redmine.periodic-apply")) {
                var edited = schedule
                edited.calendar = rule
                edited.intervalSeconds = seconds
                model.configureRedmineSchedule(edited)
            }.disabled((calendar && rule == nil) || (rule == schedule.calendar && seconds == schedule.intervalSeconds))
        }
        .onAppear { load(schedule) }
        .onChange(of: schedule.calendar) { _ in load(model.redmineSchedule) }
        .onChange(of: schedule.intervalSeconds) { seconds = $0 }
    }
}

private extension Locale {
    func shortWeekday(_ isoDay: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = self
        return calendar.shortWeekdaySymbols[isoDay % 7]
    }
}

struct SettingsView: View {
    @ObservedObject var model: DashboardModel
    let chooseSharedRoot: () -> Void
    let focusDatabaseAdmin: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var site = ""
    @State private var health = ""

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                settingsContent
            }
            .onAppear {
                if focusDatabaseAdmin { proxy.scrollTo("db-admin", anchor: .top) }
            }
        }
        .frame(width: 560, height: 465)
        .onAppear {
            model.environmentError = nil
            site = model.configuration.map { String($0.sitePort) } ?? "18080"
            health = model.configuration.map { String($0.healthPort) } ?? "18079"
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(appText("dashboardView.settings")).font(.headline)
            if model.stack.redmineOnly {
                periodicBackupSettings
            } else {
                LabeledContent(appText("dashboardView.data-folder"),
                               value: model.configuration?.sharedRoot.path ?? appText("dashboardView.unset"))
                    .textSelection(.enabled)
                Button(appText("dashboardView.choose-folder"), action: chooseSharedRoot).disabled(model.busy)
            }
            Text(LocalizedStringKey(appText("dashboardView.cli-use-init-shared-root-dir-specify"))).font(.callout)
            localEnvironment
            if model.configuration != nil && !model.stack.redmineOnly {
                DatabaseAdminSettings(model: model).id(model.databaseAdminSelection).id("db-admin")
                Divider()
                retentionSettings
                TextField(appText("dashboardView.site-port"), text: $site)
                TextField(appText("dashboardView.health-check-port"), text: $health)
                Button(appText("dashboardView.apply-ports")) {
                    if let site = UInt16(site), let health = UInt16(health) { model.setPorts(site: site, health: health) }
                }.disabled(model.busy || UInt16(site) == nil || UInt16(health) == nil)
            }
            if let operation = model.operation { ProgressView(operation) }
            if let error = model.alertText {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack { Spacer(); Button(appText("dashboardPanels.close")) { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
    }

    @State private var confirmPruning = false

    var periodicBackupSettings: some View {
        let schedule = model.redmineSchedule
        return VStack(alignment: .leading, spacing: 8) {
            Text(appText("redmine.periodic-title")).font(.headline)
            Toggle(appText("redmine.periodic-enable"), isOn: periodicSetting(\.enabled))
            if let warning = model.redmineScheduleWarning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
            PeriodicScheduleEditor(model: model)
            Stepper(value: periodicSetting(\.keep), in: RedmineBackupSchedule.keepRange) {
                LabeledContent(appText("redmine.periodic-keep"), value: String(schedule.keep))
            }
            LabeledContent(appText("redmine.periodic-destination"),
                value: model.configuration?.sharedRoot.appending(path: "redmine-backups").path ?? appText("dashboardView.unset"))
                .textSelection(.enabled)
            if model.configuration != nil {
                Text(appText("redmine.periodic-per-site")).font(.callout).foregroundStyle(.secondary)
            }
            Button(appText("redmine.periodic-change"), action: chooseSharedRoot)
            Text(appText("redmine.periodic-app-open")).font(.callout).foregroundStyle(.secondary)
        }
        .disabled(model.busy)
    }

    private func periodicSetting<Value>(_ key: WritableKeyPath<RedmineBackupSchedule, Value>) -> Binding<Value> {
        Binding(get: { model.redmineSchedule[keyPath: key] }, set: { value in
            var schedule = model.redmineSchedule
            schedule[keyPath: key] = value
            model.configureRedmineSchedule(schedule)
        })
    }

    @ViewBuilder private var retentionSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(appText("retention.title")).font(.headline)
            Button(appText("dashboardView.recheck-generations"), action: model.refreshRetention)
                .disabled(model.busy)
            if let overview = model.retention {
                if let confirmation = overview.confirmation {
                    Text(appText("retention.confirmed", confirmation.host, AppLocalization.date(confirmation.date),
                                 confirmation.version, confirmation.build))
                    Button(appText("retention.disable")) { model.confirmPruning(false) }
                } else {
                    Text(appText("retention.disabled"))
                    Button(appText("retention.enable")) { confirmPruning = true }
                        .confirmationDialog(appText("retention.enable"), isPresented: $confirmPruning) {
                            Button(appText("retention.confirm")) { model.confirmPruning(true) }
                            Button(appText("application.cancel"), role: .cancel) {}
                        } message: { Text(appText("retention.warning")) }
                }
                Text(appText("retention.protection")).font(.callout)
                ForEach(overview.sites) { usage in RetentionSiteView(model: model, usage: usage) }
                Text(appText("retention.unknown", String(overview.unidentified.count), retentionBytes(overview.unidentifiedBytes)))
                if !overview.unidentified.isEmpty {
                    Text(overview.unidentified.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                }
            }
        }
        .disabled(model.busy)
        .onAppear { model.refreshRetention() }
        Divider()
    }

    private var localEnvironment: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(appText("environment.title")).font(.headline)
            LabeledContent(appText("environment.current"), value: model.stack.home.path).textSelection(.enabled)
            LabeledContent(appText("environment.default"), value: "~/Documents/LocalRedmine")
            if model.environmentOverride {
                Text(appText("environment.override")).font(.callout)
            } else {
                if let pending = model.pendingEnvironment {
                    LabeledContent(appText("environment.pending"), value: pending.path).textSelection(.enabled)
                }
                HStack {
                    Button(appText("environment.choose"), action: chooseLocalEnvironment)
                    if model.pendingEnvironment != nil {
                        Button(appText("environment.cancel"), action: model.cancelEnvironmentSwitch)
                    }
                }
                .disabled(model.busy)
                if let error = model.environmentError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                Text(appText("environment.timing")).font(.callout)
                Text(appText("environment.behavior")).font(.callout)
            }
            Divider()
        }
    }

    private func chooseLocalEnvironment() {
        model.environmentError = nil
        let picker = NSOpenPanel()
        picker.title = appText("environment.title")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.directoryURL = (model.pendingEnvironment ?? model.stack.home).deletingLastPathComponent()
        picker.begin { result in
            if result == .OK, let url = picker.url { model.scheduleEnvironment(url) }
        }
    }
}

private func serviceName(_ service: String) -> String {
    if service.hasPrefix("redmine."), let name = RedmineLogService(rawValue: String(service.dropFirst("redmine.".count))) {
        return redmineServiceName(name)
    }
    switch service {
    case "apache": return "Apache"
    case "mariadb": return "MariaDB"
    case "save": return appText("dashboardView.save-error-log")
    case "result": return appText("dashboardView.result-log")
    default: return "PHP-FPM " + service.replacingOccurrences(of: "php-fpm-", with: "")
    }
}

private func retentionBytes(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

private struct RetentionSiteView: View {
    @ObservedObject var model: DashboardModel
    let usage: RetentionUsage
    @State private var shared = ""
    @State private var backups = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(appText("retention.shared-limit")) { TextField("", text: $shared).frame(width: 55) }
                LabeledContent(appText("retention.local-limit")) { TextField("", text: $backups).frame(width: 55) }
                Button(appText("retention.apply")) { model.setRetention(site: usage.id, shared: shared, backups: backups) }
                Text(appText("retention.archive-usage", String(usage.archives), retentionBytes(usage.archiveBytes), String(usage.pruned)))
                Text(appText("retention.backup-usage", String(usage.backups), retentionBytes(usage.backupBytes)))
                Text(appText("retention.excess", String(max(0, usage.archives - usage.sharedLimit)),
                             String(max(0, usage.backups - usage.protectedBackups.count - usage.backupLimit))))
                if let last = usage.lastCleanup { Text(appText("retention.last", last)) }
                if !usage.protectedBackups.isEmpty {
                    Text(appText("retention.protected-backups"))
                    Text(usage.protectedBackups.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                }
                if let reason = usage.deferred {
                    Text(appText("retention.deferred", reason))
                } else {
                    Text(appText("retention.preview", String(usage.candidates.count), retentionBytes(usage.reclaimableBytes),
                                 String(usage.backupCandidates.count), retentionBytes(usage.reclaimableBackupBytes)))
                    if !usage.candidates.isEmpty || !usage.backupCandidates.isEmpty {
                        Text((usage.candidates + usage.backupCandidates).joined(separator: "\n")).font(.caption).textSelection(.enabled)
                    }
                    Button(appText("retention.run")) { model.prune(usage) }
                        .disabled(usage.backupCandidates.isEmpty && (usage.candidates.isEmpty || model.retention?.confirmation == nil))
                }
            }
        } label: { Text("\(usage.name) (\(usage.id))") }
        .onAppear {
            shared = String(usage.sharedLimit)
            backups = String(usage.backupLimit)
        }
        .onChange(of: usage.sharedLimit) { shared = String($0) }
        .onChange(of: usage.backupLimit) { backups = String($0) }
    }
}

private struct BranchGenerationPanel: View {
    @ObservedObject var model: DashboardModel
    let id: UUID

    var body: some View {
        if let request = model.branchDialog, request.id == id {
            DashboardPanel(title: appText("dashboardView.branch-dialog-title", request.name, request.site),
                           close: { model.closeBranchDialog(id) }) {
                if let head = request.choice {
                    Text(appText("dashboardView.adopt-branch-confirmation",
                                 AppLocalization.date(head.createdAt), head.host, head.id))
                    Button(appText("dashboardView.adopt-branch"), role: .destructive) { model.adoptBranch(id) }
                    Button(appText("application.cancel")) { model.closeBranchDialog(id) }
                } else {
                    ForEach(request.candidates) { head in
                        let label = appText("dashboardView.branch-candidate",
                                            AppLocalization.date(head.createdAt), head.host, head.id)
                        Button(head.id == request.local ? appText("dashboardView.local-candidate", label) : label) {
                            model.chooseBranchCandidate(head.id, in: id)
                        }
                    }
                }
            }
        }
    }
}


private struct QuitPreparationFrame: NSViewRepresentable {
    let drawn: () -> Void

    func makeNSView(context: Context) -> FrameView { FrameView() }

    func updateNSView(_ view: FrameView, context: Context) {
        view.drawn = drawn
        view.needsDisplay = true
    }

    final class FrameView: NSView {
        var drawn: (() -> Void)?

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard window?.isVisible == true, !bounds.isEmpty else { return }
            drawn?()
        }
    }
}
