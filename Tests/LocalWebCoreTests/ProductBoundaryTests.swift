import Foundation
import XCTest
@testable import LocalWebCore
@testable import localredmine

final class ProductBoundaryTests: XCTestCase {
    func testLegacyLocalRootIsRefusedBeforeWriting() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appending(path: "local")
        let shared = root.appending(path: "shared")
        let config = local.appending(path: "config")
        try directory(config)
        try save("{}", to: config.appending(path: "local.json"))
        let stack = LocalStack(home: local, redmineOnly: true)
        XCTAssertThrowsError(try stack.initialize(sharedRoot: shared)) { self.assertForeignRoot($0) }
        XCTAssertThrowsError(try stack.dashboard()) { self.assertForeignRoot($0) }
        XCTAssertThrowsError(try stack.shutDown(saveChanges: true)) { self.assertForeignRoot($0) }
        XCTAssertTrue(entryIsMissing(local.appending(path: ".lock")))
        XCTAssertTrue(entryIsMissing(shared))
    }

    func testLegacySharedRootIsRefusedBeforeWriting() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appending(path: "local")
        let shared = root.appending(path: "shared")
        try directory(shared)
        let registry = shared.appending(path: "sites.json")
        try save("[]", to: registry)
        let stack = LocalStack(home: local, redmineOnly: true)
        XCTAssertThrowsError(try stack.initialize(sharedRoot: shared)) { self.assertForeignRoot($0) }
        XCTAssertTrue(entryIsMissing(local))
        XCTAssertTrue(entryIsMissing(shared.appending(path: "config/product.json")))
        XCTAssertEqual(try String(contentsOf: registry, encoding: .utf8), "[]")
    }

    func testOnlyMarkedSharedRootAndRedmineRegistrationsAreUsed() throws {
        guard Discovery.brewPrefix() != nil else { throw XCTSkip("Homebrew is required for init") }
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appending(path: "h")
        let shared = root.appending(path: "s")
        let stack = LocalStack(home: local, redmineOnly: true)
        try stack.initialize(sharedRoot: shared)
        try stack.initialize(sharedRoot: shared)
        for folder in [local, shared] {
            let marker = try decode([String: String].self, from: folder.appending(path: "config/product.json"))
            XCTAssertEqual(marker["product"], "org.localredmineserver.app")
        }
        let settings = try stack.settings()
        let legacy = Site(id: "legacy", name: "Legacy", path: "legacy", kind: .staticSite, database: nil,
                          creationId: UUID())
        try encode([legacy], to: settings.sites)
        try stack.createRedmine(id: "tracker", name: "Tracker")
        XCTAssertEqual(try stack.redmineSiteNames().map(\.id), ["tracker"])
        XCTAssertEqual(try stack.dashboard()?.sites.map(\.id), ["tracker"])
        XCTAssertThrowsError(try stack.unregisterRedmine(id: "legacy"))
        XCTAssertThrowsError(try stack.siteBackup(action: "create", site: "legacy"))
        XCTAssertThrowsError(try stack.databaseAdminStatus(target: "stack"))
        XCTAssertNoThrow(try stack.shutDown(saveChanges: true))
        XCTAssertEqual(try SiteRegistry(settings).sites.map(\.id).sorted(), ["legacy", "tracker"])
        try FileManager.default.removeItem(at: shared.appending(path: "config/product.json"))
        XCTAssertThrowsError(try stack.redmineSiteNames()) { self.assertForeignRoot($0) }
    }

    func testRedmineBackupWorkCleanupLeavesLegacyWorkAlone() throws {
        guard Discovery.brewPrefix() != nil else { throw XCTSkip("Homebrew is required for init") }
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appending(path: "h")
        let stack = LocalStack(home: local, redmineOnly: true)
        try stack.initialize(sharedRoot: root.appending(path: "s"))
        let redmineWork = try stack.backupWork()
        let legacyWork = try LocalStack(home: local).backupWork()

        try stack.reconcileFullBackupWork(stack.settings())

        XCTAssertTrue(entryIsMissing(redmineWork))
        XCTAssertFalse(entryIsMissing(legacyWork))
    }

    @MainActor
    func testCLIDeniesLegacyCommandsWithoutTouchingHome() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appending(path: "local")
        let cases: [([String], String)] = [
            (["start"], "unavailable in Local Redmine Server"),
            (["stop"], "unavailable in Local Redmine Server"),
            (["htdocs", "start"], "unavailable in Local Redmine Server"),
            (["migrate", "mamp-site"], "unavailable in Local Redmine Server"),
            (["php", "list"], "unavailable in Local Redmine Server"),
            (["site", "create", "--id", "legacy", "--kind", "wordpress"], "Only --kind redmine"),
            (["site", "create", "--id", "legacy", "--kind", "php"], "Only --kind redmine"),
            (["site", "create", "--id", "legacy", "--kind", "static"], "Only --kind redmine"),
            (["site", "set-php"], "Use site create"),
            (["db-admin", "status", "--target", "stack"], "requires --target redmine:<id>"),
        ]
        for (args, message) in cases {
            do {
                try await Localization.$languageOverride.withValue("en") {
                    try await CLI.run(["--home", local.path] + args)
                }
                XCTFail("Accepted \(args)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
            }
        }
        XCTAssertTrue(entryIsMissing(local))
    }

    func testOldEnvironmentVariablesAreIgnored() throws {
        let preferences = LocalEnvironmentPreferences(
            environment: ["LOCALWEB_HOME": "/nonexistent-legacy-root",
                          "LOCALWEB_PREFERENCES_FILE": "/nonexistent-legacy-preferences",
                          "LOCALREDMINE_PREFERENCES_FILE": "/nonexistent-redmine-preferences"])
        let resolved = preferences.resolve()
        XCTAssertEqual(resolved.current, canonical(LocalEnvironmentPreferences.defaultHome))
        XCTAssertFalse(resolved.usesEnvironmentVariable)
    }

    private func assertForeignRoot(_ error: Error) {
        guard case .localized("product.foreign-root", _) = (error as? LocalWebError)?.message else {
            return XCTFail("Unexpected error: \(error)")
        }
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try directory(root, privateAccess: true)
        return canonical(root)
    }
}
