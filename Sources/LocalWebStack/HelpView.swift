import AppKit
import LocalWebCore
import SwiftUI
import WebKit

struct DashboardHelp: View {
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(appText("application.local-web-stack-help")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appText("dashboardPanels.close"), action: close).keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if let document = Self.documentURL {
                HelpWebView(document: document)
            } else {
                Text(appText("helpView.cannot-load-help-file"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 760, height: 530)
    }

    static var documentURL: URL? { documentURL(in: AppLocalization.bundle) }

    nonisolated static func documentURL(in bundle: Bundle) -> URL? {
        return Localization.resourceBundle(in: bundle)?.url(forResource: "index", withExtension: "html")
            ?? Localization.resourceBundle(in: bundle, language: "en")?.url(forResource: "index", withExtension: "html")
    }
}

struct HelpWebView: NSViewRepresentable {
    let document: URL

    func makeCoordinator() -> Navigation {
        Navigation(document: document)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.loadFileURL(document, allowingReadAccessTo: document.deletingLastPathComponent())
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    final class Navigation: NSObject, WKNavigationDelegate {
        let document: URL

        init(document: URL) {
            self.document = document
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if url.isFileURL && url.standardizedFileURL.path == document.standardizedFileURL.path {
                return .allow
            }
            if action.navigationType == .linkActivated, let scheme = url.scheme,
               scheme == "https" || scheme == "http" {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }
    }
}
