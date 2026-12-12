import Foundation
import XCTest
@testable import LocalWebCore

final class GenerationTests: XCTestCase {
    private func manifest(_ id: String, parent: String? = nil, supersedes: [String]? = nil,
                          data: (UInt64, String)? = nil) -> Generation {
        Generation(site: "demo", database: "lw_demo", id: id, parent: parent,
                   sha256: data?.1 ?? String(repeating: "0", count: 64), size: data?.0 ?? 1,
                   createdAt: Date(), host: "Mac", product: "MariaDB",
                   version: "11.8", appVersion: "0.2.0", complete: true, supersedes: supersedes)
    }

    func testOnlyDiagnosticPreambleAndFinalTimestampAreIgnored() throws {
        let file = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(file) }
        func dump(_ tool: String, _ host: String, _ date: String, body: String) throws -> ComparableDump {
            let header = "-- MariaDB dump 10.19 \(tool)\n--\n-- Host: \(host)    Database: demo\n-- -----\n-- Server version\t11.8"
            try save(header + "\n" + body + "\n-- Dump completed on " + date + "\n", to: file)
            return try comparableDump(file)
        }
        let body = "CREATE TABLE t (id INT) AUTO_INCREMENT=3;\nINSERT INTO t VALUES (2);"
        let first = try dump("arm64", "host1", "2026-01-01 01:02:03", body: body)
        XCTAssertEqual(first, try dump("x86_64", "host2", "2026-12-01  4:05:06", body: body))
        for changed in [body.replacingOccurrences(of: "=3", with: "=4"),
                        body.replacingOccurrences(of: "(2)", with: "(1)"),
                        body + "\n-- Host: inside a stored routine"] {
            XCTAssertNotEqual(first, try dump("arm64", "host1", "2026-01-01 01:02:03", body: changed))
        }
    }

    func testLinearAndFastForward() {
        let history = GenerationHistory(records: ["a": manifest("a"), "b": manifest("b", parent: "a")])
        XCTAssertEqual(history.decision(GenerationState(generation: "b", unsaved: true), databaseExists: true), .local)
        XCTAssertEqual(history.decision(GenerationState(generation: "a"), databaseExists: true), .restore("b"))
        XCTAssertEqual(GenerationHistory().decision(GenerationState(), databaseExists: false), .local)
    }

    func testBranchAndExplicitSelection() {
        var history = GenerationHistory(records: ["a": manifest("a"), "b": manifest("b", parent: "a"),
                                                   "c": manifest("c", parent: "a")])
        XCTAssertEqual(history.decision(GenerationState(generation: "a"), databaseExists: true),
                       .blocked(StoredMessage("generations.generation-history-has-branched")))
        let selected = GenerationState(generation: "b", selectedHistory: history.fingerprint)
        XCTAssertEqual(history.decision(selected, databaseExists: true), .local)
        XCTAssertEqual(history.supersededHeads(for: GenerationState(generation: "b")), [])
        let supersedes = history.supersededHeads(for: selected)
        XCTAssertEqual(supersedes, ["c"])

        var changed = history
        changed.records["d"] = manifest("d", parent: "c")
        XCTAssertEqual(changed.supersededHeads(for: selected), [])
        XCTAssertEqual(changed.decision(selected, databaseExists: true), .blocked(StoredMessage("generations.generation-history-has-branched")))

        history.records["d"] = manifest("d", parent: "b", supersedes: supersedes)
        history.checkAncestry()
        XCTAssertEqual(history.heads, ["d"])
        XCTAssertEqual(history.decision(GenerationState(generation: "d"), databaseExists: true), .local)
        XCTAssertEqual(history.decision(GenerationState(generation: "c"), databaseExists: true), .restore("d"))
        XCTAssertEqual(history.decision(GenerationState(), databaseExists: false), .restore("d"))
        XCTAssertEqual(history.decision(GenerationState(generation: "c", unsaved: true), databaseExists: true),
                       .blocked(StoredMessage("generations.there-are-unsaved-local-changes")))
        XCTAssertNil(history.latestForUnsavedRecovery(GenerationState(generation: "c", unsaved: true)))
        XCTAssertEqual(history.latestForUnsavedRecovery(GenerationState(generation: "a", unsaved: true))?.id, "d")

        let resolvedFingerprint = history.fingerprint
        history.records["d"] = manifest("d", parent: "b")
        XCTAssertNotEqual(history.fingerprint, resolvedFingerprint)
    }

    func testPublicationRequiresCurrentHeadOrExactReviewedBranch() throws {
        let root = manifest("root")
        let a = manifest("a", parent: "root")
        let b = manifest("b", parent: "root")
        let fork = GenerationHistory(records: ["root": root, "a": a, "b": b])
        XCTAssertThrowsError(try fork.checkSnapshot(state: GenerationState(generation: "a"), supersedes: ["b"]))
        let reviewed = GenerationState(generation: "a", selectedHistory: fork.fingerprint)
        XCTAssertNoThrow(try fork.checkSnapshot(state: reviewed, supersedes: ["b"]))
        for supersedes in [[], ["b", "b"], ["root"], ["a", "b"]] {
            XCTAssertThrowsError(try fork.checkSnapshot(state: reviewed, supersedes: supersedes))
        }
        var changed = fork
        changed.records["c"] = manifest("c", parent: "b")
        XCTAssertThrowsError(try changed.checkSnapshot(state: reviewed, supersedes: ["c"]))
        let linear = GenerationHistory(records: ["root": root, "a": a])
        XCTAssertThrowsError(try linear.checkSnapshot(state: GenerationState(generation: "root"), supersedes: ["a"]))
        XCTAssertNoThrow(try linear.checkSnapshot(state: GenerationState(generation: "a"), supersedes: []))
    }

    func testInvalidSupersedesBlocksRestore() {
        for target in ["missing", "b", "a", "c"] {
            var history = GenerationHistory(records: ["a": manifest("a"),
                                                       "b": manifest("b", parent: "a", supersedes: [target]),
                                                       "c": manifest("c", parent: "b")])
            history.checkAncestry()
            guard case .blocked(let reason) = history.decision(GenerationState(), databaseExists: false) else {
                XCTFail("Invalid supersedes target accepted: \(target)")
                continue
            }
            XCTAssertTrue(reason.display.contains("supersedes"))
        }
    }

    func testUnsavedAndUnknownHistory() {
        let history = GenerationHistory(records: ["a": manifest("a"), "b": manifest("b", parent: "a")])
        XCTAssertEqual(history.decision(GenerationState(generation: "a", unsaved: true), databaseExists: true),
                       .blocked(StoredMessage("generations.there-are-unsaved-local-changes")))
        XCTAssertEqual(history.decision(GenerationState(generation: "other"), databaseExists: true),
                       .blocked(StoredMessage("generations.local-generation-missing-from-shared-history")))
        XCTAssertEqual(history.decision(GenerationState(unsaved: true), databaseExists: true),
                       .blocked(StoredMessage("generations.there-are-unsaved-local-changes")))
        XCTAssertEqual(history.decision(GenerationState(), databaseExists: true),
                       .blocked(StoredMessage("generations.generation-existing-local-database-unknown")))
    }

    func testAbsentDatabaseAndBrokenAncestor() {
        var history = GenerationHistory(records: ["a": manifest("a"), "b": manifest("b", parent: "a")])
        XCTAssertEqual(history.decision(GenerationState(), databaseExists: false), .restore("b"))
        XCTAssertEqual(history.decision(GenerationState(generation: "b"), databaseExists: false), .restore("b"))
        history.records.removeValue(forKey: "a")
        history.checkAncestry()
        XCTAssertEqual(history.issues.count, 1)
        XCTAssertTrue(history.issues[0].contains("履歴の親"))
    }

    func testIncompleteAndIncorrectHashFilesBlockPublication() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
        let settings = Settings(sharedRoot: root, brewPrefix: root, sitePort: 18080, healthPort: 18079)
        let store = GenerationStore(site: site, settings: settings, layout: Layout(root: root))
        try directory(store.folder)
        let archive = store.archive("a")
        try Data("sample".utf8).write(to: archive)
        XCTAssertEqual(try store.scan().decision(GenerationState(), databaseExists: false), .blocked(.joined([StoredMessage("generations.sync-incomplete", "a")], separator: "／")))
        let path = store.folder.appending(path: "a.json")
        let digest = try fileDigest(archive)
        try encode(manifest("a", data: (digest.size, String(repeating: "0", count: 64))), to: path)
        XCTAssertEqual(try store.scan().decision(GenerationState(), databaseExists: true),
                       .blocked(.joined([.joined([.text("a"), StoredMessage("generations.dump-s-size-or-sha-256-does")], separator: ": ")], separator: "／")))
        try encode(manifest("a", data: (digest.size, digest.sha256)), to: path)
        XCTAssertEqual(try store.scan().decision(GenerationState(), databaseExists: false), .restore("a"))
    }
    func testOnlyRecentUploadsBlockGenerationOperations() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
        let settings = Settings(sharedRoot: root, brewPrefix: root, sitePort: 38507, healthPort: 38508)
        let store = GenerationStore(site: site, settings: settings, layout: Layout(root: root))
        try directory(store.folder)
        let uploads = [".test.upload", ".test.upload.manifest"]
        for name in uploads { try save("", to: store.folder.appending(path: name)) }

        let active = try store.scan()
        XCTAssertEqual(active.issueMessages.count, uploads.count)
        XCTAssertTrue(active.unexpectedFiles.isEmpty)
        XCTAssertTrue(active.uploadWarnings.isEmpty)

        let oldDate = Date().addingTimeInterval(-3_600)
        for name in uploads {
            try fs.setAttributes([.modificationDate: oldDate], ofItemAtPath: store.folder.appending(path: name).path)
        }
        let stale = try store.scan()
        XCTAssertTrue(stale.issueMessages.isEmpty)
        XCTAssertEqual(stale.unexpectedFiles.sorted(), uploads.sorted())
        XCTAssertEqual(stale.uploadWarnings.count, uploads.count)

        let placeholder = store.folder.appending(path: ".test.sql.gz.icloud")
        try save("", to: placeholder)
        try fs.setAttributes([.modificationDate: oldDate], ofItemAtPath: placeholder.path)
        XCTAssertEqual(try store.scan().issueMessages, [StoredMessage("generations.sync-incomplete", placeholder.lastPathComponent)])
    }

    func testLegacyProofForStateDatabaseManifestAndPending() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root, sitePort: 18080, healthPort: 18079)
        let layout = Layout(root: root.appending(path: "local"))
        var site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3",
                        creationId: UUID(), creationOrigin: "legacy")
        try directory(layout.state)
        try directory(settings.dumps)
        let legacy = GenerationStore(site: site, settings: settings, layout: layout)
        try encode([site], to: settings.sites)
        try encode(GenerationState(unsaved: true), to: legacy.stateFile)
        // 0.7.0 deleted and recreated this row before either Mac assigned creation IDs.
        XCTAssertThrowsError(try legacy.ownedState { true })
        XCTAssertNil(try legacy.state().creationId)
        try directory(legacy.folder)
        let id = UUID().uuidString.lowercased()
        try save("old data", to: legacy.archive(id))
        let hash = try fileDigest(legacy.archive(id))
        let saved = manifest(id, data: (hash.size, hash.sha256))
        try encode(saved, to: legacy.folder.appending(path: "\(id).json"))
        try directory(layout.staging)
        try fs.copyItem(at: legacy.archive(id), to: legacy.staged(id))
        try encode(GenerationState(pending: saved), to: legacy.stateFile)
        XCTAssertEqual(try legacy.ownedState { true }.pending?.creationId, site.creationId)
        try save("other bytes", to: legacy.staged(id))
        try encode(GenerationState(pending: saved), to: legacy.stateFile)
        XCTAssertThrowsError(try legacy.ownedState { true })
        let draft = manifest(UUID().uuidString.lowercased(), parent: id)
        try encode(GenerationState(generation: id, unsaved: true, pending: draft), to: legacy.stateFile)
        XCTAssertEqual(try legacy.ownedState { true }.pending?.creationId, site.creationId)
        var foreignDraft = draft
        foreignDraft.creationId = UUID()
        for invalid in [GenerationState(generation: id, pending: foreignDraft, creationId: site.creationId),
                        GenerationState(unsaved: true), GenerationState(generation: "missing"),
                        GenerationState(generation: id, pending: manifest(UUID().uuidString.lowercased(), parent: "foreign"))] {
            try encode(invalid, to: legacy.stateFile)
            let original = try Data(contentsOf: legacy.stateFile)
            XCTAssertThrowsError(try legacy.ownedState { true })
            XCTAssertEqual(try Data(contentsOf: legacy.stateFile), original)
        }
        site.creationId = UUID()
        site.creationOrigin = nil
        try encode([site], to: settings.sites)
        let fresh = GenerationStore(site: site, settings: settings, layout: layout)
        XCTAssertThrowsError(try fresh.verified(id))
        XCTAssertTrue(try fresh.scan().hasForeignGenerations)
        XCTAssertTrue(try fresh.scan().records.isEmpty)
        try encode(GenerationState(generation: id), to: fresh.stateFile)
        XCTAssertThrowsError(try fresh.ownedState { true })
        try removeIfPresent(fresh.stateFile)
        try removeIfPresent(fresh.folder)
        XCTAssertThrowsError(try fresh.ownedState { true })
        XCTAssertNoThrow(try fresh.ownedState { false })
        XCTAssertTrue(entryIsMissing(fresh.stateFile))
    }

}
