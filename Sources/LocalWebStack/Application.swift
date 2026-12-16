import AppKit
import Darwin
import LocalWebCore
import SwiftUI

@main
struct LocalRedmineServerApplication {
    @MainActor
    static func main() {
        if CommandLine.arguments == [CommandLine.arguments[0], "--version"] {
            print("Local Redmine Server \(LocalStack.version)")
            return
        }
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        let application = NSApplication.shared
        let delegate = ApplicationDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { application.run() }
    }
}

struct QuitResponse {
    enum Action: Equatable { case terminate, reply(Bool), none }
    private var pending: NSApplication.TerminateReply?

    static func reason(in event: NSAppleEventDescriptor?) -> OSType? {
        let key = AEKeyword(kAEQuitReason)
        guard let value = event?.paramDescriptor(forKeyword: key) ?? event?.attributeDescriptor(forKeyword: key)
        else { return nil }
        switch value.descriptorType {
        case typeType: return value.typeCodeValue
        case typeEnumerated: return value.enumCodeValue
        default: return OSType(bitPattern: value.int32Value)
        }
    }

    mutating func request(reason: OSType?) -> NSApplication.TerminateReply {
        // Keep the ordinary event loop interactive until a system quit needs a reply.
        let system = [kAEQuitAll, kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown]
        let deferred = pending == .terminateLater || system.contains { OSType($0) == reason }
        let response: NSApplication.TerminateReply = deferred ? .terminateLater : .terminateCancel
        pending = response
        return response
    }

    mutating func complete(_ allowed: Bool) -> Action {
        guard let pending else { return .none }
        self.pending = nil
        if pending == .terminateLater { return .reply(allowed) }
        return allowed ? .terminate : .none
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var quitResponse = QuitResponse()
    private let model: DashboardModel

    override init() {
        let preferences = LocalEnvironmentPreferences()
        let environment = preferences.prepareForLaunch()
        model = DashboardModel(stack: LocalStack(home: environment.current, redmineOnly: true),
                               environmentPreferences: preferences, environment: environment)
        super.init()
    }
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(sheetDidBecomeKey(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        let dashboard = DashboardView(model: model)
            .environment(\.locale, AppLocalization.locale)
            .task { [model] in await model.monitor() }
            .task { [model] in await model.monitorRedmineBackups() }
            .task { [model] in await model.monitorSavePauses() }
        let window = NSWindow(contentViewController: NSHostingController(rootView: dashboard))
        window.title = "Local Redmine Server"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 1040, height: 640))
        window.contentMinSize = NSSize(width: 800, height: 520)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.dashboardBecameActive()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        model.dashboardBecameActive()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitLog.notice("applicationShouldTerminate received")
        let request = model.quitState.terminationRequest
        if request == .terminate { return .terminateNow }
        let reason = QuitResponse.reason(in: NSAppleEventManager.shared().currentAppleEvent)
        let response = quitResponse.request(reason: reason)
        guard request == .begin else { return response }
        model.requestQuit(completion: { [self] allowed in
            quitLog.notice("AppKit termination reply: \(allowed, privacy: .public)")
            switch quitResponse.complete(allowed) {
            case .terminate: sender.terminate(nil)
            case .reply(let allowed): sender.reply(toApplicationShouldTerminate: allowed)
            case .none: break
            }
        }, showSaveReport: { text in
            let alert = NSAlert()
            alert.messageText = appText("application.database-save-completed")
            alert.informativeText = text
            alert.addButton(withTitle: appText("dashboardPanels.close"))
            alert.runModal()
        }, displayProgress: { [weak self] in
            self?.window?.contentView?.layoutSubtreeIfNeeded()
            self?.window?.displayIfNeeded()
        }, waitForPreparationFrame: { [model] in
            let deadline = ContinuousClock.now + .milliseconds(500)
            while !model.quitPreparationDrawn, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
            }
            if !model.quitPreparationDrawn { quitLog.error("DB save preparation frame was not observed") }
        }, choose: quitChoice)
        if sender.isHidden { sender.unhide(nil) }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        if let window { dismissSheets(on: window) }
        window?.makeKeyAndOrderFront(nil)
        return response
    }

    func applicationWillTerminate(_ notification: Notification) {
        quitLog.notice("applicationWillTerminate received")
    }

    @objc private func sheetDidBecomeKey(_ notification: Notification) {
        guard let sheet = notification.object as? NSWindow, sheet.isSheet else { return }
        // Let AppKit deliver Quit to the delegate while a SwiftUI sheet is open.
        sheet.preventsApplicationTerminationWhenModal = false
    }

    private func dismissSheets(on window: NSWindow) {
        for sheet in window.sheets {
            dismissSheets(on: sheet)
            window.endSheet(sheet, returnCode: .cancel)
        }
    }

    private func quitChoice(_ error: String) -> DashboardModel.QuitChoice {
        let alert = NSAlert()
        alert.messageText = appText("application.cannot-finish-before-quitting")
        if model.stack.redmineOnly {
            let logs = model.quitLogs
            let view = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    Text(verbatim: error).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if logs.count == 1, let log = logs.first {
                    Button(appText("progress.openLog")) { NSWorkspace.shared.open(log.url) }
                } else if !logs.isEmpty {
                    Menu(appText("redmine.quit-logs")) {
                        ForEach(logs, id: \.url) { log in
                            Button(log.name) { NSWorkspace.shared.open(log.url) }
                        }
                    }
                }
            }.frame(width: 440, height: 220))
            view.frame.size = view.fittingSize
            alert.accessoryView = view
        } else {
            alert.informativeText = error
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: appText("application.retry"))
        alert.addButton(withTitle: appText(model.stack.redmineOnly ? "redmine.quit-cancel" : "application.cancel"))
        if let alternative = model.quitAlternative {
            alert.addButton(withTitle: appText(alternative == .quitAnyway ? "redmine.quit-anyway" : "application.quit-without-saving"))
        }
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .retry
        case .alertThirdButtonReturn:
            guard let alternative = model.quitAlternative else { return .cancel }
            if alternative == .quitAnyway { return .discard }
            let confirm = NSAlert()
            confirm.messageText = appText("application.quit-without-saving-2")
            confirm.informativeText = appText("application.unsaved-changes-will-remain-this-mac-s")
            confirm.alertStyle = .warning
            confirm.addButton(withTitle: appText("application.cancel"))
            confirm.addButton(withTitle: appText("application.quit-without-saving-3"))
            return confirm.runModal() == .alertSecondButtonReturn ? .discard : .cancel
        default:
            return .cancel
        }
    }

    @objc private func showHelp() {
        guard model.quitState == .idle else { return }
        window?.makeKeyAndOrderFront(nil)
        model.showingHelp = true
    }

    @objc private func showSettings() {
        guard let window else { return }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if window.attachedSheet == nil, NSApp.modalWindow == nil {
            model.openSettings()
        }
    }

    @objc private func showAbout() {
        let bundle = Bundle.main
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: "Local Redmine Server"]
        if bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") == nil {
            options[.applicationVersion] = appText("application.development-build")
        }
        if bundle.object(forInfoDictionaryKey: "NSHumanReadableCopyright") == nil {
            options[.credits] = NSAttributedString(string: "Copyright © 2026 Kimiya Kitani")
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    static func makeApplicationMenu(target: ApplicationDelegate?) -> NSMenu {
        let app = NSMenu(title: "Local Redmine Server")
        app.addItem(withTitle: appText("application.about-local-web-stack"), action: #selector(showAbout),
                    keyEquivalent: "").target = target
        app.addItem(.separator())
        let settings = app.addItem(withTitle: appText("application.settings"), action: #selector(showSettings),
                                   keyEquivalent: ",")
        settings.target = target
        settings.keyEquivalentModifierMask = .command
        app.addItem(.separator())
        // Keep the macOS Hide shortcut with the app's compact visible menu.
        let hide = app.addItem(withTitle: "", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hide.isHidden = true
        hide.allowsKeyEquivalentWhenHidden = true
        app.addItem(withTitle: appText("application.quit-local-web-stack"), action: #selector(NSApplication.terminate(_:)),
                    keyEquivalent: "q")
        return app
    }

    private func installMenu() {
        let bar = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = Self.makeApplicationMenu(target: self)
        bar.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: appText("application.edit"))
        for (title, action, key) in [(appText("application.cut"), "cut:", "x"), (appText("application.copy"), "copy:", "c"),
                                     (appText("application.paste"), "paste:", "v"), (appText("application.select-all"), "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        bar.addItem(editItem)
        let helpItem = NSMenuItem()
        let help = NSMenu(title: appText("application.help"))
        help.addItem(withTitle: appText("application.local-web-stack-help"), action: #selector(showHelp), keyEquivalent: "?")
            .target = self
        helpItem.submenu = help
        bar.addItem(helpItem)
        NSApp.mainMenu = bar
        NSApp.helpMenu = help
    }
}
