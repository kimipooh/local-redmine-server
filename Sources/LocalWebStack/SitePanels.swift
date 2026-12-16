import AppKit
import LocalWebCore
import SwiftUI

struct RedmineCreationPanel: View {
    private enum Mode { case new, backup, generation }

    @ObservedObject var model: DashboardModel
    let close: () -> Void

    @State private var mode = Mode.new
    @State private var legacyGeneration = true
    @State private var id = ""
    @State private var name = ""
    @State private var locale = Localization.language
    @State private var importing = false
    @State private var presentingSteps = false
    @State private var dependencies: Result<RedmineDependencies, Error>?

    var body: some View {
        DashboardPanel(title: appText("redmine.add-site"), close: close, closeDisabled: importing,
                       scrollContent: mode != .backup || legacyGeneration) {
            if !importing && !presentingSteps {
                Picker(appText("redmine.import.mode"), selection: $mode) {
                    Text(appText("sitePanels.create-new")).tag(Mode.new)
                    Text(appText("redmine.import.title")).tag(Mode.backup)
                    Text(appText("redmine.restore-generation")).tag(Mode.generation)
                }.pickerStyle(.radioGroup)
            }
            if mode == .generation {
                let candidates = (model.configuration?.sites ?? []).filter { model.hasRedmineBackup($0) }
                if candidates.isEmpty { Text(appText("redmine.handoff-no-backup")) }
                ForEach(candidates) { site in
                    Button("\(site.name) (\(site.id))") {
                        model.selectSite(site.id)
                        close()
                    }.disabled(model.busy)
                }
            } else {
                if !importing && !presentingSteps {
                    TextField(appText("mampImportPanel.site-id"), text: $id)
                    TextField(appText("mampImportPanel.display-name-optional"), text: $name)
                }
                if mode == .backup {
                    if !importing && !presentingSteps {
                        Picker(appText("redmine.migration.format"), selection: $legacyGeneration) {
                            Text(appText("redmine.migration.generation")).tag(true)
                            Text("Hyper-V").tag(false)
                        }.pickerStyle(.radioGroup)
                    }
                    if legacyGeneration {
                        RedmineGenerationImportPanel(model: model, id: $id, name: $name)
                    } else {
                        RedmineImportPanel(model: model, id: $id, name: $name, running: $importing, presentingSteps: $presentingSteps)
                    }
                } else {
                    TextField(appText("redmine.initial-language"), text: $locale)
                    switch dependencies {
                    case .success(let report):
                        ForEach(report.reasons, id: \.self) { Text($0).foregroundStyle(.red) }
                        if let command = report.installCommand {
                            Text(command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }
                    case .failure(let error):
                        Text(error.localizedDescription).foregroundStyle(.red)
                    case nil:
                        ProgressView(appText("redmine.checking-dependencies"))
                    }
                    Button(appText("redmine.recheck-dependencies")) { Task { await checkDependencies() } }
                    Button(appText("sitePanels.create")) {
                        model.createRedmine(id: id, name: name.isEmpty ? nil : name, locale: locale)
                        close()
                    }.keyboardShortcut(.defaultAction).disabled(
                        model.busy || id.isEmpty || locale.isEmpty || (try? dependencies?.get().reasons.isEmpty) != true
                    )
                }
            }
        }
        .interactiveDismissDisabled(importing)
        .task(id: mode) { if mode == .new { await checkDependencies() } }
    }

    private func checkDependencies() async {
        dependencies = nil
        do {
            let report = try await model.redmineCreationPreflight()
            if !Task.isCancelled { dependencies = .success(report) }
        } catch {
            if !Task.isCancelled { dependencies = .failure(error) }
        }
    }
}

struct SiteCreationPanel: View {
    @ObservedObject var model: DashboardModel
    let htdocs: URL
    let close: () -> Void

    @State private var kind = SiteKind.wordpress
    @State private var id = ""
    @State private var name = ""
    @State private var path = ""
    @State private var php = ""
    @State private var database = false
    @State private var existingFolder = false
    @State private var selectedPath = ""
    @State private var folderError: String?
    @State private var username = ""
    @State private var email = ""
    @State private var password = ""
    @State private var importBackup = false
    @State private var importing = false
    @State private var redmineLocale = "ja"
    @State private var redmineDependencies: RedmineDependencies?
    @State private var redmineDependencyError: String?

    var body: some View {
        DashboardPanel(title: appText("sitePanels.add-site"), close: close, closeDisabled: importing) {
            Form {
                Picker(appText("sitePanels.type"), selection: $kind) {
                    Text("WordPress").tag(SiteKind.wordpress)
                    Text(appText("redmine.name")).tag(SiteKind.redmine)
                    Text(appText("sitePanels.empty-php-site")).tag(SiteKind.php)
                    Text(appText("dashboardView.static-site")).tag(SiteKind.staticSite)
                }.disabled(importing)
                if kind == .redmine {
                    Picker(appText("redmine.import.mode"), selection: $importBackup) {
                        Text(appText("sitePanels.create-new")).tag(false)
                        Text(appText("redmine.import.title")).tag(true)
                    }.disabled(importing)
                }
                TextField(appText("mampImportPanel.site-id"), text: $id).disabled(importing)
                TextField(appText("mampImportPanel.display-name-optional"), text: $name).disabled(importing)
                if kind == .redmine && importBackup {
                    RedmineImportPanel(model: model, id: $id, name: $name, running: $importing)
                } else if kind == .redmine {
                    TextField(appText("redmine.initial-language"), text: $redmineLocale)
                    if let redmineDependencies {
                        ForEach(redmineDependencies.reasons, id: \.self) {
                            Text($0).foregroundStyle(.red)
                        }
                        if let command = redmineDependencies.installCommand {
                            LabeledContent(appText("redmine.install-command")) {
                                Text(command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    } else if let redmineDependencyError {
                        Text(redmineDependencyError).foregroundStyle(.red)
                    } else {
                        ProgressView(appText("redmine.checking-dependencies"))
                    }
                    Button(appText("redmine.recheck-dependencies")) {
                        Task { await checkRedmineDependencies() }
                    }
                } else {
                    if kind != .staticSite {
                        Picker(appText("dashboardView.php-series"), selection: $php) {
                            Text(appText("mampImportPanel.automatic")).tag("")
                            ForEach(model.availablePHP, id: \.series) { Text($0.series).tag($0.series) }
                        }
                    }
                    if kind == .php { Toggle(appText("sitePanels.create-database"), isOn: $database) }
                    Picker(appText("sitePanels.site-folder"), selection: $existingFolder) {
                        Text(appText("sitePanels.create-new")).tag(false)
                        Text(appText("sitePanels.existing-folder")).tag(true)
                    }
                    if existingFolder {
                        LabeledContent(appText("sitePanels.folder-htdocs")) {
                            Button(selectedPath.isEmpty ? appText("sitePanels.choose") : selectedPath, action: chooseFolder)
                        }
                        if let folderError { Text(folderError).foregroundStyle(.red) }
                    } else {
                        TextField(appText("sitePanels.path-relative-htdocs-defaults-site-id"), text: $path)
                    }
                }
                if kind == .wordpress {
                    TextField(appText("sitePanels.admin-username"), text: $username)
                    TextField(appText("sitePanels.admin-email"), text: $email)
                    SecureField(appText("sitePanels.admin-password"), text: $password)
                }
            }
            if kind != .redmine || !importBackup {
                creationButtons
            }
        }
        .task(id: kind) {
            if kind == .redmine { await checkRedmineDependencies() }
        }
    }

    private var creationButtons: some View {
        HStack {
            Spacer()
            Button(appText("sitePanels.create")) {
                if kind == .redmine {
                    model.createRedmine(id: id, name: name.isEmpty ? nil : name,
                                        locale: redmineLocale.trimmingCharacters(in: .whitespacesAndNewlines))
                    close()
                    return
                }
                let setup = kind == .wordpress ? WordPressSetup(username: username, email: email, password: password) : nil
                model.createSite(id: id, name: name.isEmpty ? nil : name,
                                 path: existingFolder ? selectedPath : (path.isEmpty ? nil : path),
                                 kind: kind, php: kind == .staticSite || php.isEmpty ? nil : php,
                                 database: kind == .php && database, existingFolder: existingFolder, wordpress: setup)
                password = ""
                close()
            }.keyboardShortcut(.defaultAction)
                .disabled(model.busy || id.isEmpty || (kind == .redmine
                    ? redmineDependencies?.reasons.isEmpty != true || redmineLocale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    : (existingFolder && selectedPath.isEmpty) ||
                      (kind == .wordpress && (username.isEmpty || email.isEmpty || password.isEmpty))))
        }
    }

    @MainActor
    private func checkRedmineDependencies() async {
        redmineDependencies = nil
        redmineDependencyError = nil
        do {
            let result = try await model.redmineCreationPreflight()
            if !Task.isCancelled { redmineDependencies = result }
        } catch {
            if !Task.isCancelled { redmineDependencyError = error.localizedDescription }
        }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.title = appText("sitePanels.choose-site-folder-htdocs")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = htdocs
        picker.begin { result in
            guard result == .OK, let url = picker.url else { return }
            let prefix = htdocs.standardizedFileURL.path + "/"
            let chosen = url.standardizedFileURL.path
            if chosen.hasPrefix(prefix) {
                selectedPath = String(chosen.dropFirst(prefix.count))
                folderError = nil
            } else {
                selectedPath = ""
                folderError = appText("sitePanels.choose-folder-htdocs")
            }
        }
    }
}

struct SiteDeletionPanel: View {
    let review: DashboardModel.DeleteReview
    @ObservedObject var model: DashboardModel
    @State private var trashFolder = false

    var body: some View {
        let plan = (trashFolder ? review.trashFolder : nil) ?? review.keepFolder
        DashboardPanel(title: appText("sitePanels.delete-site"), close: { model.deleteReview = nil }) {
            if review.keepFolder.isWordPress {
                Toggle(appText("sitePanels.move-wordpress-folder-to-trash"), isOn: $trashFolder)
                    .disabled(review.trashFolder == nil || plan.blocked != nil)
            } else if review.trashFolder != nil {
                Toggle(appText("sitePanels.move-folder-trash-as-well"), isOn: $trashFolder)
            }
            Text(appText("sitePanels.items-delete")).font(.headline)
            ForEach(plan.removes, id: \.self) { Text($0) }
            if !plan.keeps.isEmpty {
                Text(appText("sitePanels.items-keep")).font(.headline)
                ForEach(plan.keeps, id: \.self) { Text($0) }
            }
            if let blocked = plan.blocked {
                Label(blocked, systemImage: "exclamationmark.triangle")
            }
            HStack {
                Spacer()
                Button(appText("sitePanels.delete"), role: .destructive) { model.deleteSite(review, trashFolder: trashFolder) }
                    .disabled(model.busy || plan.blocked != nil)
            }
        }
    }
}

struct SiteConnectionPanel: View {
    let info: DashboardModel.ConnectionInfo
    let close: () -> Void
    @State private var showPassword = false

    var body: some View {
        DashboardPanel(title: appText("dashboardView.connection-details"), close: close) {
            if let connection = info.connection {
                connectionRow(appText("sitePanels.database-name"), connection.database)
                connectionRow(appText("sitePanels.user"), connection.user)
                connectionRow(appText("sitePanels.password"), connection.password, display: showPassword ? nil : "••••••••")
                Toggle(appText("sitePanels.show-password"), isOn: $showPassword)
                connectionRow(appText("sitePanels.socket"), connection.socket)
                connectionRow(appText("sitePanels.host"), connection.host)
            } else {
                Text(appText("sitePanels.no-connection-settings-exist-this-mac-start"))
            }
        }
    }

    private func connectionRow(_ title: String, _ value: String, display: String? = nil) -> some View {
        LabeledContent(title) {
            Text(display ?? value).textSelection(.enabled)
            Button(appText("application.copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }.accessibilityLabel(appText("sitePanels.copy", String(describing: title)))
        }
    }
}
