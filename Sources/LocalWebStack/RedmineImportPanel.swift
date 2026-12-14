import AppKit
import LocalWebCore
import SwiftUI

@MainActor
final class RedmineImportSuggestion: ObservableObject {
    @Published private var token: UUID?
    private var originalID: String?
    private var suggestedID: String?
    var inspecting: Bool { token != nil }

    func invalidate() { token = nil }
    func idChanged(to id: String) {
        if id != originalID { originalID = nil }
        if id != suggestedID { suggestedID = nil }
    }

    func select(_ file: URL, generation: Bool, model: DashboardModel, id: Binding<String>, failure: Binding<String?>) {
        invalidate()
        failure.wrappedValue = nil
        if id.wrappedValue == suggestedID { id.wrappedValue = "" }
        suggestedID = nil
        guard generation || id.wrappedValue.isEmpty else { return }
        start(selection: { (model.stack.home, id.wrappedValue) }) {
            try await model.suggestedRedmineImportID(from: file, generation: generation)
        } apply: { result in
            do {
                let next = try result.get()
                if id.wrappedValue.isEmpty {
                    self.suggestedID = next
                    id.wrappedValue = next
                }
            } catch { failure.wrappedValue = error.localizedDescription }
        }
    }

    @discardableResult
    func start(selection: @escaping () -> (URL, String), read: @escaping () async throws -> String,
               apply: @escaping (Result<String, Error>) -> Void) -> Task<Void, Never> {
        let original = selection()
        originalID = original.1
        let request = UUID()
        token = request
        return Task {
            let result: Result<String, Error>
            do { result = .success(try await read()) }
            catch { result = .failure(error) }
            guard token == request else { return }
            token = nil
            guard originalID != nil, selection() == original else { return }
            apply(result)
        }
    }
}

struct RedmineImportPanel: View {
    @ObservedObject var model: DashboardModel
    @Binding var id: String
    @Binding var name: String
    @Binding var running: Bool
    @State private var folder: URL?
    @State private var report: RedmineImportReport?
    @State private var progress: RedmineImportProgress?
    @State private var pending: [RedmineImportProgress] = []
    @State private var failure: String?
    @State private var cancellation: RedmineImportCancellation?
    @StateObject private var suggestion = RedmineImportSuggestion()

    private var phase: RedmineImportPresentation { .init(report: report, progress: progress, running: running) }

    var body: some View {
        if !pending.isEmpty && !running {
            Menu(appText("redmine.import.pending")) {
                ForEach(pending, id: \.attempt) { value in
                    Button(value.site) {
                        id = value.site
                        name = value.name
                        selectPending(value.site)
                    }
                }
            }
        }
        LabeledContent(appText("redmine.import.folder")) {
            Button(folder?.lastPathComponent ?? appText("sitePanels.choose"), action: chooseFolder)
                .accessibilityLabel(appText("redmine.import.folder"))
                .disabled(running || phase == .retry)
        }
        if let report { reportView(report) }
        if let progress {
            if let current = progress.current { Text(current.label) }
            DisclosureGroup(appText("redmine.import.last-stage", progress.completed.label)) {
                ForEach(RedmineImportStage.allCases.filter { $0 <= progress.completed }, id: \.self) { stage in
                    Label(stage.label, systemImage: "checkmark")
                }
            }
            if let error = progress.failure { Text(restoreDisplayText(error)).foregroundStyle(.red) }
            if progress.completed == .complete {
                Text(appText("redmine.import.finished"))
                if let settings = progress.originallyEnabled {
                    integrationSummary(settings, webhooks: progress.webhookCount ?? 0)
                }
            }
        }
        if let failure { Text(restoreDisplayText(failure)).foregroundStyle(.red) }
        HStack {
            if suggestion.inspecting { ProgressView() }
            switch phase {
            case .running:
                ProgressView()
                if let cancellation {
                    Button(appText("redmine.import.cancel")) { cancellation.cancel() }
                }
            case .retry:
                Button(appText("redmine.import.retry")) { start(retry: true) }
                Button(appText("redmine.import.discard"), role: .destructive) { discard() }
            case .complete:
                EmptyView()
            case .awaitingCheck, .rejected, .ready:
                Button(appText("redmine.import.check")) { check() }
                    .disabled(folder == nil || id.isEmpty || model.busy)
                Button(appText("redmine.import.start")) { start(retry: false) }
                    .disabled(phase != .ready || model.busy)
            }
        }
        .disabled(suggestion.inspecting)
        .onDisappear { suggestion.invalidate() }
        .onChange(of: model.stack.home) { _ in
            suggestion.invalidate()
            folder = nil
            report = nil
            failure = nil
        }
        .task {
            await loadPending()
            selectPending(id)
        }
        .onChange(of: id) { value in
            suggestion.idChanged(to: value)
            selectPending(value)
        }
        .onChange(of: name) { _ in report = nil }
    }

    private func reportView(_ report: RedmineImportReport) -> some View {
        Group {
            ForEach(report.checks, id: \.item) { check in
                LabeledContent(appText("redmine.import.check.\(check.item)")) {
                    if let reason = check.detail { Text(restoreDisplayText(reason)).foregroundStyle(.red) }
                    else { Image(systemName: "checkmark").accessibilityLabel(appText("redmine.import.passed")) }
                }
            }
            if !report.ignoredFiles.isEmpty {
                LabeledContent(appText("redmine.import.ignored"), value: report.ignoredFiles.joined(separator: ", "))
            }
            LabeledContent(appText("redmine.import.compose-redmine"), value: report.redmineImage ?? appText("redmine.import.unknown"))
            LabeledContent(appText("redmine.import.compose-db"), value: report.databaseImage ?? appText("redmine.import.unknown"))
            if let version = report.databaseVersion {
                LabeledContent(appText("redmine.import.dump-db"), value: "MariaDB \(version)")
            }
            ForEach(report.counts.keys.sorted(), id: \.self) { table in
                LabeledContent(appText("redmine.import.count.\(table)"), value: (report.counts[table] ?? 0).formatted())
            }
            Text(appText("redmine.import.attachments", report.attachmentFiles.formatted(), bytes(report.attachmentBytes),
                         report.missingAttachments.formatted(), report.unreferencedAttachments.formatted()))
            Text(appText("redmine.import.capacity", bytes(report.requiredBytes), bytes(report.availableBytes)))
            if !report.originallyEnabled.isEmpty {
                integrationSummary(report.originallyEnabled, webhooks: report.counts["webhooks"] ?? 0)
            }
        }
    }

    private func integrationSummary(_ settings: [String: Bool], webhooks: UInt64) -> some View {
        VStack(alignment: .leading) {
            Text(appText("redmine.import.mail-help"))
            Text(appText("redmine.import.webhook-help", webhooks.formatted()))
            if settings["autofetch_changesets"] != nil { Text(appText("redmine.import.repository-help")) }
        }
    }

    private func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    private func selectPending(_ value: String) {
        progress = pending.first { $0.site == value }
        report = nil
        failure = nil
    }

    private func loadPending() async {
        do { pending = try await model.redmineImportRecords().filter { $0.completed != .complete } }
        catch { failure = error.localizedDescription }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        folder = selected
        report = nil
        suggestion.select(selected, generation: false, model: model, id: $id, failure: $failure)
    }

    private func check() {
        guard let folder else { return }
        running = true
        failure = nil
        Task {
            defer { running = false }
            do { report = try await model.checkRedmineImport(folder, id: id, name: name.isEmpty ? nil : name) }
            catch { failure = error.localizedDescription }
        }
    }

    private func start(retry: Bool) {
        let token = RedmineImportCancellation()
        running = true
        cancellation = token
        failure = nil
        Task {
            defer { running = false; cancellation = nil }
            do {
                report = try await model.importRedmine(folder, id: id, name: name.isEmpty ? nil : name,
                    retry: retry, cancellation: token) { progress = $0 }
                await loadPending()
            } catch {
                await loadPending()
                progress = pending.first { $0.site == id }
                failure = error.localizedDescription
            }
        }
    }

    private func discard() {
        running = true
        Task {
            defer { running = false }
            do {
                try await model.discardRedmineImport(id)
                await loadPending()
                selectPending(id)
            } catch { failure = error.localizedDescription }
        }
    }
}

struct RedmineGenerationImportPanel: View {
    @ObservedObject var model: DashboardModel
    @Binding var id: String
    @Binding var name: String
    @StateObject private var suggestion = RedmineImportSuggestion()
    @State private var archive: URL?
    @State private var key: URL?
    @State private var failure: String?
    @State private var confirmWithoutKey = false

    var body: some View {
        LabeledContent(appText("redmine.migration.generation")) {
            Button(archive?.lastPathComponent ?? appText("sitePanels.choose")) {
                guard let selected = chooseFile() else { return }
                archive = selected
                key = nil
                confirmWithoutKey = false
                suggestion.select(selected, generation: true, model: model, id: $id, failure: $failure)
            }.accessibilityLabel(appText("redmine.migration.generation"))
        }
        .onDisappear { suggestion.invalidate() }
        .onChange(of: model.stack.home) { _ in
            suggestion.invalidate()
            archive = nil
            key = nil
            failure = nil
        }
        .onChange(of: id) { suggestion.idChanged(to: $0) }
        LabeledContent(appText("redmine.migration.key")) {
            Button(key?.lastPathComponent ?? appText("sitePanels.choose")) {
                if let file = chooseFile() { key = file }
            }.accessibilityLabel(appText("redmine.migration.key"))
            if key != nil {
                Button(appText("redmine.clear-cipher-key")) { key = nil }
            }
        }
        Text(appText("redmine.generation-key-guidance")).font(.callout)
        if suggestion.inspecting { ProgressView() }
        if let failure { Text(restoreDisplayText(failure)).foregroundStyle(.red) }
        Button(appText("redmine.import.start")) { startImport(withoutKey: false) }
            .disabled(!canImport)
        if key == nil {
            Button(appText("redmine.continue-without-key")) { confirmWithoutKey = true }
                .disabled(!canImport)
                .alert(appText("redmine.import-without-key"), isPresented: $confirmWithoutKey) {
                    Button(appText("redmine.continue-without-key"), role: .destructive) {
                        startImport(withoutKey: true)
                    }
                    Button(appText("redmine.cancel"), role: .cancel) {}
                } message: {
                    Text(appText("redmine.without-key-confirmation"))
                }
        }
    }

    private var canImport: Bool { !suggestion.inspecting && !id.isEmpty && archive != nil && !model.busy }

    private func startImport(withoutKey: Bool) {
        guard canImport, let archive else { return }
        let key = withoutKey ? nil : self.key
        failure = nil
        model.migrateRedmine(archive, id: id, name: name.isEmpty ? nil : name, key: key, withoutKey: withoutKey)
    }

    private func chooseFile() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}
