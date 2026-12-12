import AppKit
import LocalWebCore
import SwiftUI

struct MAMPImportPanel: View {
    @ObservedObject var model: DashboardModel
    let close: () -> Void

    @State private var discovery: MAMPSiteDiscovery?
    @State private var discoveryError: String?
    @State private var checking = false
    @State private var folder: URL?
    @State private var id = ""
    @State private var name = ""
    @State private var php = ""

    private var selectedSite: MAMPWordPressSite? {
        discovery?.sites.first { $0.folder == folder }
    }

    var body: some View {
        DashboardPanel(title: appText("mampImportPanel.import-from-mamp"), close: {
            if model.mampImportStage == nil { close() }
        }) {
            if let result = model.mampImportResult {
                Text(appText("mampImportPanel.import-complete")).font(.headline)
                Text(result.url.absoluteString).textSelection(.enabled)
                if !result.warnings.isEmpty {
                    Label(result.warnings.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled)
                }
                Button(appText("dashboardView.open-site")) { NSWorkspace.shared.open(result.url) }
            } else if let stage = model.mampImportStage {
                ProgressView(stage.progressLabel)
            } else {
                if let error = model.mampImportError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                HStack {
                    if checking {
                        ProgressView().controlSize(.small)
                        Text(appText("mampImportPanel.checking-mamp-mysql"))
                    } else if let discovery {
                        Text(discovery.mysqlRunning ? appText("mampImportPanel.mamp-mysql-running") : appText("mampImportPanel.mamp-mysql-stopped"))
                    } else {
                        Text(discoveryError ?? appText("mampImportPanel.cannot-check-mamp-status"))
                            .foregroundStyle(.red)
                    }
                    Spacer()
                    Button(appText("mampImportPanel.check-again")) { Task { await refresh() } }.disabled(checking)
                }
                if discovery?.mysqlRunning == true {
                    Label(appText("mampImportPanel.stop-mysql-mamp-then-click-check-again"), systemImage: "exclamationmark.triangle")
                }
                if let sites = discovery?.sites, !sites.isEmpty {
                    Picker(appText("mampImportPanel.detected-wordpress-sites"), selection: $folder) {
                        Text(Localization.selectSite).tag(nil as URL?)
                        ForEach(sites) { site in
                            Text(appText("mampImportPanel.db-multisite", String(describing: site.folder.path), String(describing: site.database), String(describing: site.multisite ? appText("mampImportPanel.yes") : appText("mampImportPanel.no"))))
                                .tag(Optional(site.folder))
                        }
                        if let folder, selectedSite == nil { Text(folder.path).tag(Optional(folder)) }
                    }
                }
                HStack {
                    Button(appText("mampImportPanel.choose-another-folder"), action: chooseFolder)
                    if let folder, selectedSite == nil {
                        Text(folder.path).truncationMode(.middle).lineLimit(1).textSelection(.enabled)
                    }
                }
                if selectedSite?.multisite == true {
                    Text(appText("mampImportPanel.use-stage-4-migration-procedure-multisite"))
                }
                Form {
                    TextField(appText("mampImportPanel.site-id"), text: $id)
                    TextField(appText("mampImportPanel.display-name-optional"), text: $name)
                    Picker(appText("dashboardView.php-series"), selection: $php) {
                        Text(appText("mampImportPanel.automatic")).tag("")
                        ForEach(model.availablePHP, id: \.series) { Text($0.series).tag($0.series) }
                    }
                }
                HStack {
                    Spacer()
                    Button(appText("mampImportPanel.import")) {
                        guard let folder else { return }
                        model.importMAMPSite(folder: folder, id: id, name: name.isEmpty ? nil : name,
                                             php: php.isEmpty ? nil : php)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || checking || discovery?.mysqlRunning != false || folder == nil ||
                              id.isEmpty || selectedSite?.multisite == true)
                }
            }
        }
        .alert(MAMPImportFailure.title, isPresented: $model.showsMAMPImportWarning) {
            Button(appText("dashboardPanels.close"), role: .cancel) {}
        } message: {
            Text(model.mampImportError ?? "")
        }
        .task { await refresh() }
    }

    private func refresh() async {
        checking = true
        defer { checking = false }
        do {
            discovery = try await Task.detached { try Discovery.mampWordPressSites() }.value
            discoveryError = nil
        } catch {
            discovery = nil
            discoveryError = error.localizedDescription
        }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.title = appText("mampImportPanel.choose-mamp-wordpress-site-folder")
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.begin { result in
            if result == .OK { folder = picker.url }
        }
    }
}
