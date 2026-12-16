import LocalWebCore
import SwiftUI

struct DashboardPanel<Content: View>: View {
    let title: String
    let close: () -> Void
    var closeDisabled = false
    var scrollContent = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appText("dashboardPanels.close"), action: close).keyboardShortcut(.cancelAction)
                    .disabled(closeDisabled)
            }
            if scrollContent {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { content() }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                content()
            }
        }.padding(20).frame(width: 660, height: 435)
    }
}

struct SoftwareCheckPanel: View {
    let report: SoftwareCheck?
    let databaseAdminPHP: (series: String?, option: DatabaseAdminPHP?)?
    let checking: Bool
    var redmineOnly = false
    let close: () -> Void

    var body: some View {
        DashboardPanel(title: appText("dashboardPanels.required-software"), close: close) {
            if checking {
                ProgressView(appText("dashboardPanels.checking-local-homebrew-information"))
            } else if let report {
                switch report.freshness {
                case .stale(let date):
                    Text(appText("dashboardPanels.homebrew-information-may-be-out-date-last", String(describing: AppLocalization.date(date))))
                        .textSelection(.enabled)
                case .unknown:
                    Text(appText("dashboardPanels.cannot-read-or-parse-homebrew-information-or"))
                case .recent(let date):
                    Text(appText("dashboardPanels.homebrew-information-last-updated", String(describing: AppLocalization.date(date)))).foregroundStyle(.secondary)
                }
                softwareRows(report.stackItems)
                Divider()
                Text(appText("dashboardPanels.redmine-software")).font(.headline).accessibilityAddTraits(.isHeader)
                if !redmineOnly {
                    Text(appText("dashboardPanels.redmine-software-scope")).foregroundStyle(.secondary)
                }
                softwareRows(report.redmineItems)
                Divider()
                Text(appText("dashboardPanels.redmine-db-admin")).font(.headline).accessibilityAddTraits(.isHeader)
                softwareRows(report.databaseAdministrationItems)
                LabeledContent(appText("databaseAdmin.php"), value: databaseAdminPHP.map {
                    if let option = $0.option { return DatabaseAdminPresentation.phpLabel(option) }
                    if let series = $0.series { return appText("databaseAdmin.missing-series", series) }
                    return appText("databaseAdmin.select-php")
                } ?? appText("databaseAdmin.unavailable"))
            }
        }
    }

    private func softwareRows(_ items: [SoftwareCheck.Item]) -> some View {
        ForEach(items) { item in
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(item.name)　\(requirementLabel(item))").font(.headline)
                    if let formula = item.formula { Text(formula).textSelection(.enabled) }
                }
                if item.required {
                    Text(item.reasons.joined(separator: Localization.listSeparator)).foregroundStyle(.secondary)
                } else if item.formula == "mariadb@11.8" {
                    Text(appText("dashboardPanels.no-registered-site-uses-database")).foregroundStyle(.secondary)
                }
                HStack {
                    Text(appText("dashboardPanels.installed-version", String(describing: item.installed.label)))
                    if let update = item.update {
                        Text(appText("dashboardPanels.available-update", String(describing: update)))
                    } else {
                        Text(item.updateKnown ? appText("dashboardPanels.no-update-local-homebrew-information") : appText("dashboardPanels.cannot-determine-whether-an-update-available"))
                            .foregroundStyle(.secondary)
                    }
                }
                if let command = item.command {
                    Text(command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
    }

    private func requirementLabel(_ item: SoftwareCheck.Item) -> String {
        guard item.required else { return appText("dashboardPanels.optional") }
        return appText(item.section == .stack ? "dashboardPanels.required" : "dashboardPanels.needed-for-redmine")
    }
}
