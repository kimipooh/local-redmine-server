import Foundation
import XCTest
@testable import LocalWebCore

final class SoftwareCheckTests: XCTestCase {
    func testBundlerVersionUsesConfiguredRubyAndAcceptsBothOutputFormats() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let software = RedmineSoftware(settings: settings)
        XCTAssertEqual(software.bundlerVersion(), .missing)
        try directory(software.bundle.deletingLastPathComponent())
        try save("Bundler fixture read by Ruby", to: software.bundle)
        let checkInvocation = #"""
            [ "$#" -eq 2 ] && [ "$1" = "${0%/*}/bundle" ] && [ "$2" = --version ] || exit 2
            """#
        for (output, expected) in [("4.1.0", "4.1.0"), ("Bundler version 2.6.9", "2.6.9"),
                                   ("4.1.0.pre.1", "4.1.0.pre.1")] {
            try makeExecutable(software.ruby, checkInvocation + "\nprintf '%s\\n' '\(output)'")
            XCTAssertEqual(software.bundlerVersion(), .installed(expected))
        }
        try makeExecutable(software.ruby, checkInvocation + "\necho 'Bundler version unknown'")
        XCTAssertEqual(software.bundlerVersion(), .unavailable)
        try makeExecutable(software.ruby, checkInvocation + "\necho 4.1.0; exit 1")
        XCTAssertEqual(software.bundlerVersion(), .unavailable)
    }

    func testApacheModuleReportsIncludedWhenReadable() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let software = RedmineSoftware(settings: settings)
        XCTAssertEqual(software.version("mod_proxy_http"), .missing)
        try directory(software.apacheModules)
        try save("synthetic module", to: software.apacheModules.appending(path: "mod_proxy_http.so"))
        XCTAssertEqual(software.version("mod_proxy_http"), .installed(coreText("softwareCheck.apache-module-verified")))
    }

    func testMissingRedmineSoftwareIsSeparateFromRegularStackRequirements() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        try directory(stack.layout.config)
        try encode(settings, to: stack.layout.settings)
        let php = DashboardSite(id: "demo-php", name: "Demo PHP", php: "8.5", usesDatabase: false,
                                url: settings.htdocs, published: false, generations: nil, lastError: nil, kind: .php)
        let normal = stack.checkSoftware(sites: [php], htdocsPHP: nil, php: []).report
        XCTAssertEqual(normal.stackItems.filter(\.required).compactMap(\.formula), ["httpd", "php@8.5"])
        XCTAssertEqual(normal.redmineItems.map(\.name), ["Ruby (≥ 4.0.4)", "Bundler", "mod_proxy_http"])
        XCTAssertEqual(normal.databaseAdministrationItems.compactMap(\.formula), [])
        XCTAssertTrue(normal.databaseAdministrationItems.allSatisfy { !$0.required })
        XCTAssertTrue((normal.redmineItems + normal.databaseAdministrationItems).allSatisfy { $0.installed == .missing })
        let formulas = normal.items.compactMap(\.formula)
        XCTAssertEqual(Set(formulas).count, formulas.count)
        XCTAssertEqual(normal.items.filter { $0.command == "brew install php@8.5" }.count, 1)

        let withoutSharedPHP = stack.checkSoftware(sites: [], htdocsPHP: nil, php: []).report
        XCTAssertEqual(withoutSharedPHP.stackItems.filter(\.required).compactMap(\.formula), ["httpd"])
        XCTAssertEqual(withoutSharedPHP.databaseAdministrationItems.compactMap(\.formula), [])
    }

    func testServiceVersionsUseConfiguredBinariesWhileStopped() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let prefix = root.appending(path: "brew")
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: prefix,
                                sitePort: 18080, healthPort: 18079)
        try directory(stack.layout.config)
        try encode(settings, to: stack.layout.settings)
        XCTAssertEqual(stack.serviceVersions(), ["apache": .missing, "mariadb": .missing])

        let maria = settings.maria.appending(path: "bin/mariadbd")
        try makeExecutable(settings.httpd, "printf 'Server version: Apache/2.4.71 (Unix)\\nServer built: 2026\\n'")
        try makeExecutable(maria, "printf 'mariadbd  Ver 11.8.10-MariaDB for osx10.23 on arm64 (Homebrew)\\n'")
        XCTAssertEqual(stack.serviceVersions(), ["apache": .installed("2.4.71"), "mariadb": .installed("11.8.10")])

        try makeExecutable(settings.httpd, "echo 'unrecognized Apache output'")
        try makeExecutable(maria, "echo 'mariadbd  Ver 11.8.10-MariaDB'; exit 1")
        XCTAssertEqual(stack.serviceVersions(), ["apache": .unavailable, "mariadb": .unavailable])
    }

    func testRequiredSoftwareUsesRegisteredSitesAndHtdocsSelection() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let prefix = root.appending(path: "brew")
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: prefix,
                                sitePort: 18080, healthPort: 18079)
        try directory(stack.layout.config)
        try encode(settings, to: stack.layout.settings)
        let empty = stack.checkSoftware(sites: [], htdocsPHP: nil, php: []).report
        XCTAssertEqual(empty.stackItems.map(\.required), [true, true, false])
        XCTAssertEqual(empty.stackItems.last?.command, "brew install mariadb@11.8")

        let wordpress = DashboardSite(id: "wp", name: "wordpress", php: "8.3", usesDatabase: true,
                                      url: URL(string: "http://localhost:18080/wordpress/")!,
                                      published: false, generations: nil, lastError: nil)
        let items = stack.checkSoftware(sites: [wordpress], htdocsPHP: "8.4", php: []).report.stackItems
        XCTAssertEqual(items.map(\.required), [true, true, true, true, true])
        XCTAssertEqual(items[2].reasons, ["wordpress が DB を使用"])
        XCTAssertEqual(items[3].reasons, ["wordpress が使用"])
        XCTAssertEqual(items[4].reasons, ["「Apache＋PHP」で選択"])
        XCTAssertEqual(items[4].command, "brew install php@8.4")
        XCTAssertFalse(items.contains { $0.updateKnown })
    }

    func testHomebrewVersionOutputAndExecutionFailure() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let brew = root.appending(path: "bin/brew")
        func version() -> BinaryVersion { .readHomebrew(brew) }
        XCTAssertEqual(version(), .missing)
        for value in ["7.0.19", "7.0.19-43-ge88a432", "7.0.19-dirty", "7.0.19-43-ge88a432-dirty"] {
            try makeExecutable(brew, "echo 'Homebrew \(value)'\necho 'Homebrew/homebrew-core (git revision abc)'")
            XCTAssertEqual(version(), .installed(value))
        }
        for output in ["Homebrew >=4.3.0 (shallow or no git repository)", "Homebrew 7.0.19-preview", "", "unknown"] {
            try makeExecutable(brew, "echo '\(output)'")
            XCTAssertEqual(version().label, "導入済み（バージョン不明）")
        }
        let development = BinaryVersion.installed("7.0.19-43-ge88a432")
        for (candidate, command) in [("7.0.18", nil), ("7.0.19", nil), ("7.0.20", "brew update")] {
            let item = SoftwareCheck.Item.assess(name: "Homebrew", formula: nil, reasons: [],
                                                 installed: development, packageVersion: development.brewReleaseVersion,
                                                 candidate: candidate)
            XCTAssertTrue(item.updateKnown)
            XCTAssertEqual(item.command, command)
        }
        try makeExecutable(brew, "echo 'Homebrew 7.0.19'; exit 1")
        XCTAssertEqual(version(), .unavailable)
        try makeExecutable(brew, "exec /bin/sleep 15")
        XCTAssertEqual(version(), .unavailable)
    }

    func testHomebrewCandidatesAndMalformedMetadata() throws {
        let data = Data(#"{"formulae":[{"name":"httpd","versions":{"stable":"2.4.71"},"revision":1}]}"#.utf8)
        let versions = try XCTUnwrap(BrewFormulaInfo.versions(from: data))
        let item = SoftwareCheck.Item.assess(name: "Apache", formula: "httpd", reasons: ["配信"],
                                            installed: .installed("2.4.71"), packageVersion: "2.4.71",
                                            candidate: versions["httpd"])
        XCTAssertTrue(item.updateKnown)
        XCTAssertEqual(item.update, "2.4.71_1")
        XCTAssertEqual(item.command, "brew upgrade httpd")

        let malformed = BrewFormulaInfo.versions(from: Data(#"{"formulae":[{"name":"httpd"}]}"#.utf8))
        XCTAssertNil(malformed)
        let unknown = SoftwareCheck.Item.assess(name: "Apache", formula: "httpd", reasons: ["配信"],
                                               installed: .installed("2.4.71"), packageVersion: "2.4.71",
                                               candidate: malformed?["httpd"])
        XCTAssertFalse(unknown.updateKnown)
        XCTAssertNil(unknown.update)
        XCTAssertNil(unknown.command)
    }

    func testHomebrewFreshnessBoundaryIsSevenDays() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let boundary = now - 7 * 24 * 60 * 60
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(boundary, now: now), .stale(boundary))
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(boundary + 1, now: now), .recent(boundary + 1))
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(nil, now: now), .unknown)
        XCTAssertEqual(SoftwareCheck.Freshness.evaluate(now + 1, now: now), .unknown)
    }

    private func makeExecutable(_ url: URL, _ script: String) throws {
        try directory(url.deletingLastPathComponent())
        try save("#!/bin/sh\n" + script + "\n", to: url)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}
