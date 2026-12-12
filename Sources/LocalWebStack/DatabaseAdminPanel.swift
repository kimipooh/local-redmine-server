import LocalWebCore
import SwiftUI

enum DatabaseAdminPresentation {
    static func guidance(status: DatabaseAdminStatus?) -> (reason: String, next: String)? {
        guard let status else { return nil }
        if let reason = status.permissions?.reason { return (reason, "") }
        if status.permissions?.state == .stopped {
            let block: DatabaseAdminBlock = status.connection.accountState == .unconfigured ? .unset : .databaseStopped
            return guidance(block: block, hasPHP: !status.phpOptions.isEmpty)
        }
        if let block = status.blocked {
            return guidance(block: block, hasPHP: !status.phpOptions.isEmpty)
        }
        if status.phpOptions.first(where: { $0.series == status.selectedPHP })?.compatibility == .startupError {
            return (DatabaseAdminCompatibility.startupError.label, appText("databaseAdmin.retry"))
        }
        return nil
    }

    static func guidance(block: DatabaseAdminBlock, hasPHP: Bool?) -> (reason: String, next: String) {
        let next = switch block {
        case .unset: appText("databaseAdmin.setup-guidance")
        case .databaseStopped: appText("databaseAdmin.start-db-guidance")
        case .phpMissing where hasPHP == false: appText("databaseAdmin.install-php")
        default: block.nextAction
        }
        return (block.reason, next)
    }

    static func phpLabel(_ option: DatabaseAdminPHP) -> String {
        "\(option.series) (\(option.version)) · \(option.compatibility.label)"
    }
}

struct DatabaseAdminPasswordDraft {
    var password = ""
    var confirmation = ""

    var validationError: String? {
        guard (8...128).contains(password.count),
              password.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            return Localization.text("dbAdmin.password-format", arguments: [])
        }
        return password == confirmation ? nil : appText("databaseAdmin.mismatch")
    }
}

private struct DatabaseAdminTargetPicker: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        Picker(appText("databaseAdmin.target"), selection: Binding(
            get: { model.databaseAdminSelection }, set: model.selectDatabaseAdminTarget
        )) {
            ForEach(model.databaseAdminPickerTargets, id: \.self) { target in
                let name = model.databaseAdminTargetName(target)
                if target == model.databaseAdminSelection, model.databaseAdminSelectionReason != nil {
                    Text(appText("databaseAdmin.unavailable-target", name)).tag(target).disabled(true)
                } else {
                    Text(name).tag(target)
                }
            }
            ForEach(model.unavailableDatabaseSites) { site in
                let target = DatabaseAdminTargetIdentity(id: "redmine:" + site.id, creationID: site.redmineCreationID)
                if target != model.databaseAdminSelection, let reason = model.databaseUnavailableReason(site) {
                    Text("\(model.databaseAdminTargetName(target)) — \(reason)").tag(target).disabled(true)
                }
            }
        }.disabled(model.databaseAdminInteractionLocked)
    }
}

private struct DatabaseAdminSelectedTarget: View {
    @ObservedObject var model: DashboardModel

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = AppLocalization.locale
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        LabeledContent(appText("databaseAdmin.selected-target")) {
            DatabaseAdminText(model.databaseAdminTargetName(model.databaseAdminSelection))
        }
        LabeledContent("MariaDB", value: model.databaseVerificationLabel)
        if !model.databasePanelChecking, let users = model.databaseAdminStatus?.permissions?.users {
            DatabaseAdminText(Localization.text("dbAdmin.users", arguments: [users.isEmpty ? appText("redmine.none-yet") : users.joined(separator: ", ")]))
        }
        if !model.databasePanelChecking, let date = model.databaseAdminLastChecked {
            Text(appText("databaseAdmin.last-checked", Self.time.string(from: date)))
                .foregroundStyle(.secondary)
        }
        if !model.databasePanelChecking, let instance = model.databaseAdminInstance {
            LabeledContent(appText("databaseAdmin.instance-target")) {
                DatabaseAdminText(model.databaseAdminTargetName(instance))
            }
            if instance != model.databaseAdminSelection {
                DatabaseAdminText(appText("databaseAdmin.instance-other-target"))
            }
        }
    }
}

struct DatabaseAdminText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

private struct DatabaseAdminFeedback: View {
    @ObservedObject var model: DashboardModel
    var showsGuidance = true

    var body: some View {
        if model.databaseAdminUnavailable {
            ProgressView(appText(model.databaseAdminChecking ? "dashboardView.checking" : "databaseAdmin.working"))
                .controlSize(.small)
        }
        if let message = model.databaseAdminMessage {
            DatabaseAdminText(message)
        }
        if showsGuidance, !model.databasePanelChecking, let guidance = model.databaseAdminGuidance {
            DatabaseAdminText([guidance.reason, guidance.next].filter { !$0.isEmpty }.joined(separator: " "))
        }
    }
}

struct DatabaseAdminPanel: View {
    @ObservedObject var model: DashboardModel

    @State private var showsDetails = false
    @State private var showsUnavailableSites: Bool

    init(model: DashboardModel, expandsUnavailableSites: Bool = false) {
        self.model = model
        _showsUnavailableSites = State(initialValue: expandsUnavailableSites)
    }
    @AccessibilityFocusState private var focusHeading: Bool

    private var version: String {
        if let checked = model.adminSoftware {
            return checked.phpMyAdminVersion ?? appText(checked.phpMyAdminInstalled
                ? "databaseAdmin.version-unknown" : "databaseAdmin.not-installed")
        }
        return model.softwareReport?.items.first { $0.formula == "phpmyadmin" }?.installed.label
            ?? appText("databaseAdmin.unchecked")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(appText("databaseAdmin.title")).font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($focusHeading).fixedSize()
                if showsUnavailableSites && !model.unavailableDatabaseSites.isEmpty {
                    Spacer()
                    unavailableSitesToggle
                } else {
                    DatabaseAdminTargetPicker(model: model)
                }
            }
            if !model.unavailableDatabaseSites.isEmpty {
                if showsUnavailableSites {
                    unavailableSites
                    DatabaseAdminTargetPicker(model: model)
                } else {
                    unavailableSitesToggle
                }
            }
            WrappingRow(spacing: 5) {
                actionButton("databaseAdmin.start-db", reason: model.databaseStartBlock) {
                    model.controlDatabaseService(start: true)
                }
                actionButton("databaseAdmin.stop-db", reason: model.databaseStopBlock) {
                    model.controlDatabaseService(start: false)
                }
                actionButton("databaseAdmin.open", reason: model.databaseAdminOpenBlock, action: model.openDatabaseAdmin)
                actionButton("databaseAdmin.stop", reason: model.databaseCloseBlock, action: model.stopDatabaseAdmin)
            }
            HStack {
                Text(appText("databaseAdmin.login-user-name"))
                Text(verbatim: LocalStack.databaseAdminUsername).monospaced()
                Spacer()
                Text(model.databasePanelChecking ? appText("dashboardView.checking")
                     : (model.databaseAdminAccountState ?? .unverified).label)
                    .foregroundStyle(.secondary)
            }
            WrappingRow(spacing: 5) {
                Button(appText("databaseAdmin.check-status"), action: model.refreshDatabaseAdmin)
                    .disabled(model.databaseAdminInteractionLocked || model.databaseAdminSelectionReason != nil)
                Button(appText("databaseAdmin.details")) { showsDetails.toggle() }
                    .popover(isPresented: $showsDetails, arrowEdge: .bottom) { details }

            }
        }
        .font(.callout).controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background {
            if model.databaseAdminFocus != nil {
                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.10))
            }
        }
        .onChange(of: model.databaseAdminFocus) { focusHeading = $0 != nil }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var databaseUsers: String {
        if model.databasePanelChecking { return appText("dashboardView.checking") }
        guard let users = model.databaseAdminStatus?.permissions?.users else { return appText("databaseAdmin.unchecked") }
        return users.isEmpty ? appText("redmine.none-yet") : users.joined(separator: ", ")
    }

    private var phpMyAdminState: String {
        if model.databasePanelChecking { return appText("dashboardView.checking") }
        guard let status = model.databaseAdminStatus else { return appText("databaseAdmin.unchecked") }
        if status.instanceUnverifiedReason != nil { return appText("redmine.state-unverified") }
        guard status.instanceTarget != nil else { return appText("redmine.stopped") }
        let state = appText(status.instanceRunning ? "databaseAdmin.running" : "redmine.state-unverified")
        guard let target = model.databaseAdminInstance, target != model.databaseAdminSelection else { return state }
        return "\(state) · \(model.databaseAdminTargetName(target))"
    }

    private func actionButton(_ key: String, reason: String?, action: @escaping () -> Void) -> some View {
        let title = appText(key)
        let help = model.databaseAdminUnavailable
            ? appText(model.databaseAdminChecking ? "dashboardView.checking" : "databaseAdmin.working")
            : reason.map(model.databaseActionExplanation) ?? ""
        return Button(title, action: action)
            .disabled(model.databaseAdminUnavailable || reason != nil)
            .accessibilityLabel(title)
            .help(help.isEmpty ? title : help)
            .accessibilityHint(Text(verbatim: help))
    }

    private var unavailableSitesToggle: some View {
        Button {
            showsUnavailableSites.toggle()
        } label: {
            Label(appText("databaseAdmin.unavailable-sites"),
                  systemImage: showsUnavailableSites ? "chevron.down" : "chevron.right")
        }
        .buttonStyle(.plain)
        .accessibilityValue(appText(showsUnavailableSites ? "dashboardView.expanded" : "dashboardView.collapsed"))
    }

    private var unavailableSites: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.unavailableDatabaseSites) { site in
                LabeledContent(site.name) {
                    Button(appText("databaseAdmin.show-site")) { model.selectSite(site.id) }
                }
                if let reason = model.databaseUnavailableReason(site) { DatabaseAdminText(reason) }
            }
        }
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                DatabaseAdminSelectedTarget(model: model)
                LabeledContent("phpMyAdmin", value: version)
                ForEach(model.databaseActionReasons, id: \.self) { DatabaseAdminText($0).foregroundStyle(.secondary) }
                if !model.databasePanelChecking, model.databaseAdminState == .stopped,
                   let guidance = model.databaseAdminGuidance,
                   !model.databaseActionReasons.contains(guidance.reason + " " + guidance.next) {
                    DatabaseAdminText(guidance.next).foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    DatabaseAdminText("MariaDB · \(model.databaseVerificationLabel)")
                    DatabaseAdminText("phpMyAdmin · \(phpMyAdminState)")
                }
                DatabaseAdminText(Localization.text("dbAdmin.users", arguments: [databaseUsers]))
                phpPicker
                Button(appText("databaseAdmin.settings")) {
                    showsDetails = false
                    model.openDatabaseAdminSettings()
                }.disabled(model.busy || model.databaseAdminUnavailable)
                DatabaseAdminFeedback(model: model, showsGuidance: false)
                if let selected = model.adminSoftware?.phpOptions.first(where: { $0.series == model.databaseAdminPHP }) {
                    ForEach(selected.reasons, id: \.self) { DatabaseAdminText($0) }
                    if let error = selected.lastError { DatabaseAdminText(error) }
                }
                Divider()
                Button(appText("dashboardView.connection-details"), action: model.showDatabaseAdminConnection)
                    .disabled(model.databaseAdminInteractionLocked || model.databaseAdminSelectionReason != nil)
                if let info = model.databaseAdminConnection {
                    LabeledContent(appText("databaseAdmin.account")) { DatabaseAdminText((model.databaseAdminAccountState ?? .unverified).label) }
                    LabeledContent(appText("sitePanels.socket")) { DatabaseAdminText(info.socket.path) }
                    LabeledContent(appText("sitePanels.user")) { DatabaseAdminText(info.username) }
                    DatabaseAdminText(info.instructions)
                }
                if model.databaseAdminAccountState == .verified {
                    DatabaseAdminText(appText("databaseAdmin.login-failed-guidance"))
                }
            }.padding(12)
        }
        .font(.callout).controlSize(.small)
        .frame(width: 370, height: 340)
    }

    private var phpPicker: some View {
        let checked = model.adminSoftware?.phpOptions ?? []
        let series = Array(Set(model.availablePHP.map(\.series) + checked.map(\.series)))
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        let selected = model.databaseAdminPHP
        return Picker(appText("databaseAdmin.php"), selection: Binding(get: { selected }, set: { value in
            if let value, value != selected { model.selectDatabaseAdminPHP(value) }
        })) {
            if !series.contains(selected ?? "") {
                Text(selected.map { appText("databaseAdmin.missing-series", $0) } ?? appText("databaseAdmin.unchecked"))
                    .tag(selected)
            }
            ForEach(series, id: \.self) { item in
                Text(checked.first { $0.series == item }.map(DatabaseAdminPresentation.phpLabel)
                     ?? (item + " · " + appText("databaseAdmin.unchecked")))
                    .tag(Optional(item))
            }
        }.disabled(model.databaseAdminUnavailable || series.isEmpty)
    }
}

struct DatabaseAdminSettings: View {
    @ObservedObject var model: DashboardModel
    @State private var draft = DatabaseAdminPasswordDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(appText("databaseAdmin.title")).font(.headline).accessibilityAddTraits(.isHeader)
            DatabaseAdminTargetPicker(model: model)
            DatabaseAdminSelectedTarget(model: model)
            LabeledContent(appText("databaseAdmin.account"), value: stateLabel)
            Button(appText("databaseAdmin.check-status"), action: model.refreshDatabaseAdmin)
                .disabled(model.databaseAdminInteractionLocked || model.databaseAdminSelectionReason != nil)
            Text(appText("databaseAdmin.password-help"))
            SecureField(appText("databaseAdmin.new-password"), text: $draft.password)
                .privacySensitive().accessibilityValue(Text(""))
            SecureField(appText("databaseAdmin.confirm-password"), text: $draft.confirmation)
                .privacySensitive().accessibilityValue(Text(""))
            if let error = draft.validationError { Text(error).font(.callout).foregroundStyle(.secondary) }
            Button(appText(model.databaseAdminConfigured == true ? "databaseAdmin.change-password" : "databaseAdmin.set-password")) {
                model.submitDatabaseAdminPassword(&draft)
            }.disabled(draft.validationError != nil || model.databaseAdminUnavailable || model.databaseAdminPasswordBlock != nil)
            if let reason = model.databaseAdminPasswordBlock, reason != model.databaseAdminGuidance?.reason {
                DatabaseAdminText(reason)
            }
            DatabaseAdminFeedback(model: model)
        }
        .onDisappear { draft = .init() }
    }

    private var stateLabel: String {
        if model.databasePanelChecking { return appText("dashboardView.checking") }
        return (model.databaseAdminAccountState ?? .unverified).label
    }
}
