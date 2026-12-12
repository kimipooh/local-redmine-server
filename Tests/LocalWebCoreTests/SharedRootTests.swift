import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class SharedRootTests: XCTestCase {
    func testInitialSetupLeavesLegacyDistributionFolderAlone() throws {
        try withSharedRoot { _, original, destination in
            let releases = original.sharedRoot.appending(path: "releases")
            XCTAssertTrue(entryIsMissing(releases))
            // A file at this path exposes any leftover assumption that it must be a directory.
            try Data("legacy".utf8).write(to: releases)
            let stack = LocalStack(home: destination)
            try stack.initialize(sharedRoot: original.sharedRoot)
            XCTAssertEqual(try stack.dashboard()?.sharedRoot, original.sharedRoot)
            XCTAssertEqual(try Data(contentsOf: releases), Data("legacy".utf8))
        }
    }

    func testRelinksMovedSharedRootAndLoadsDashboard() throws {
        try withSharedRoot { stack, original, destination in
            let site = Site(id: "demo", name: "Demo", path: "demo", kind: .staticSite, database: nil, php: nil)
            try directory(original.htdocs.appending(path: site.path))
            try encode([site], to: original.sites)
            try fs.moveItem(at: original.sharedRoot, to: destination)

            XCTAssertThrowsError(try stack.dashboard()) {
                XCTAssertTrue($0.localizedDescription.contains("データ保存フォルダが見つかりません: \(original.sharedRoot.path)"))
                XCTAssertTrue($0.localizedDescription.contains("移動先のフォルダーを選択"))
            }

            let aliasURL = destination.deletingLastPathComponent().appending(path: "alias")
            try fs.createSymbolicLink(at: aliasURL, withDestinationURL: destination)
            try stack.initialize(sharedRoot: aliasURL)
            try stack.initialize(sharedRoot: destination)

            let saved = try decode(Settings.self, from: stack.layout.settings)
            XCTAssertEqual(saved.sharedRoot.path, canonical(destination).path)
            XCTAssertEqual(saved.brewPrefix, original.brewPrefix)
            XCTAssertEqual(saved.sitePort, original.sitePort)
            XCTAssertEqual(saved.healthPort, original.healthPort)
            let dashboard = try XCTUnwrap(stack.dashboard())
            XCTAssertEqual(dashboard.sharedRoot.path, saved.sharedRoot.path)
            XCTAssertEqual(dashboard.sites.map(\.id), [site.id])
        }
    }

    func testRejectsRelinkWhenOriginalRootHasAnEntry() throws {
        try withSharedRoot { stack, original, destination in
            let settings = try Data(contentsOf: stack.layout.settings)
            try directory(destination.appending(path: "htdocs"))
            try encode([Site](), to: destination.appending(path: "sites.json"))

            func assertRejected() throws {
                XCTAssertThrowsError(try stack.initialize(sharedRoot: destination)) {
                    XCTAssertEqual($0.localizedDescription, "このローカル環境フォルダは別のデータ保存フォルダに接続されています")
                }
                XCTAssertEqual(try Data(contentsOf: stack.layout.settings), settings)
            }
            try assertRejected()
            try fs.removeItem(at: original.sharedRoot)
            try fs.createSymbolicLink(at: original.sharedRoot,
                                      withDestinationURL: destination.appending(path: "missing"))
            try assertRejected()
        }
    }

    func testRejectsRelinkWithoutValidSitesAndPreservesSettings() throws {
        try withSharedRoot { stack, original, destination in
            let settings = try Data(contentsOf: stack.layout.settings)
            try fs.moveItem(at: original.sharedRoot, to: destination)
            let sites = destination.appending(path: "sites.json")
            try fs.removeItem(at: sites)

            XCTAssertThrowsError(try stack.initialize(sharedRoot: destination)) {
                XCTAssertTrue($0.localizedDescription.contains("sites.json が見つかりません"))
            }
            XCTAssertFalse(fs.fileExists(atPath: sites.path))
            XCTAssertEqual(try Data(contentsOf: stack.layout.settings), settings)

            let invalidSite = Site(id: "demo", name: "Demo", path: "../outside", kind: .staticSite,
                                   database: nil, php: nil)
            try encode([invalidSite], to: sites)
            XCTAssertThrowsError(try stack.initialize(sharedRoot: destination)) {
                XCTAssertTrue($0.localizedDescription.contains("sites.json を確認できません"))
            }
            XCTAssertEqual(try Data(contentsOf: stack.layout.settings), settings)
        }
    }

    func testRejectsSymlinkHtdocsInCurrentAndMovedRoot() throws {
        try withSharedRoot { stack, original, destination in
            let settings = try Data(contentsOf: stack.layout.settings)
            let realHtdocs = original.sharedRoot.deletingLastPathComponent().appending(path: "real-htdocs")
            try fs.moveItem(at: original.htdocs, to: realHtdocs)
            try fs.createSymbolicLink(at: original.htdocs, withDestinationURL: realHtdocs)

            XCTAssertThrowsError(try stack.dashboard()) {
                XCTAssertEqual($0.localizedDescription, "実ディレクトリを確認できません: \(original.htdocs.path)")
            }
            try fs.moveItem(at: original.sharedRoot, to: destination)
            XCTAssertThrowsError(try stack.initialize(sharedRoot: destination)) {
                XCTAssertEqual($0.localizedDescription,
                               "実ディレクトリを確認できません: \(destination.appending(path: "htdocs").path)")
            }
            XCTAssertEqual(try Data(contentsOf: stack.layout.settings), settings)
        }
    }

    func testRejectsRelinkWhileAnyOwnedServiceIsRunning() throws {
        try withSharedRoot { stack, original, destination in
            let settings = try Data(contentsOf: stack.layout.settings)
            try fs.moveItem(at: original.sharedRoot, to: destination)
            let process = try XCTUnwrap(identity(getpid()))
            let stale = ProcessIdentity(pid: process.pid, start: process.start - 1, executable: process.executable)

            for name in ["apache", "mariadb", "php-fpm-8.3", "dbsave"] {
                let record = stack.layout.record(name)
                try encode(ServiceRecord(process: process, transition: nil, error: nil), to: record)
                XCTAssertThrowsError(try stack.initialize(sharedRoot: destination)) {
                    XCTAssertTrue($0.localizedDescription.contains("サービスを停止"), name)
                }
                XCTAssertEqual(try Data(contentsOf: stack.layout.settings), settings)
                try encode(ServiceRecord(process: stale, transition: nil, error: nil), to: record)
            }
            try stack.initialize(sharedRoot: destination)
        }
    }

    private func withSharedRoot(_ test: (LocalStack, Settings, URL) throws -> Void) throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let shared = root.appending(path: "shared")
        guard Discovery.brewPrefix() != nil else { throw XCTSkip("初回設定には Homebrew が必要です") }
        try stack.initialize(sharedRoot: shared)
        try stack.setPorts(site: 28080, health: 28079)
        let existing = try decode(Settings.self, from: stack.layout.settings)
        let original = Settings(sharedRoot: existing.sharedRoot, brewPrefix: root.appending(path: "custom-brew"),
                                sitePort: existing.sitePort, healthPort: existing.healthPort)
        try encode(original, to: stack.layout.settings)
        try test(stack, original, root.appending(path: "moved"))
    }
}
