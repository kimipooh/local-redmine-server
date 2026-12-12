import Foundation
import XCTest
@testable import LocalWebCore

final class RetentionTests: XCTestCase {
    private var root: URL!
    private var shared: URL!
    private var mac: LocalStack!
    private var store: GenerationStore!

    override func setUpWithError() throws {
        root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        shared = root.appending(path: "shared")
        mac = try makeMac("mac-a")
        let settings = try mac.settings()
        let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3", creationId: UUID())
        try encode([site], to: settings.sites)
        store = GenerationStore(site: site, settings: settings, layout: mac.layout)
        try directory(store.folder)
    }

    override func tearDownWithError() throws { try removeIfPresent(root) }

    private func makeMac(_ name: String) throws -> LocalStack {
        let stack = LocalStack(home: root.appending(path: name))
        let layout = stack.layout
        let settings = Settings(sharedRoot: shared, brewPrefix: root, sitePort: 19080, healthPort: 19079)
        for dir in [settings.htdocs, layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups] {
            try directory(dir)
        }
        try encode(settings, to: layout.settings)
        return stack
    }

    @discardableResult private func add(_ id: String, parent: String? = nil, supersedes: [String]? = nil) throws -> Generation {
        let sql = root.appending(path: "fixture.sql")
        try save("SELECT '\(id)';\n-- Dump completed\n", to: sql)
        let gzip = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-nc", sql.path], outputFile: store.archive(id))
        guard gzip.ok else { throw LocalWebError(gzip.text) }
        let digest = try fileDigest(store.archive(id))
        let generation = Generation(site: "demo", database: "lw_demo", id: id, parent: parent, sha256: digest.sha256,
            size: digest.size, createdAt: Date(), host: "Test Mac", product: "MariaDB", version: "11.8",
            appVersion: "1.0.0", complete: true, supersedes: supersedes, creationId: store.site.creationId)
        try encode(generation, to: store.folder.appending(path: "\(id).json"))
        return generation
    }

    private func chain(_ count: Int) throws {
        for n in 1...count { try add("g\(n)", parent: n == 1 ? nil : "g\(n-1)") }
    }

    private func usage(_ stack: LocalStack? = nil) throws -> RetentionUsage {
        try XCTUnwrap((stack ?? mac).retentionOverview().sites.first)
    }

    func testLegacyDefaultsPerMacLimitsAndInvalidValues() throws {
        let b = try makeMac("mac-b")
        XCTAssertEqual(try usage().sharedLimit, 7)
        XCTAssertEqual(try usage().backupLimit, 2)
        try mac.setRetentionLimits(site: "demo", shared: 3, backups: 4)
        XCTAssertEqual(try usage(b).sharedLimit, 3)
        XCTAssertEqual(try usage(b).backupLimit, 2)
        for (s, l) in [(0, 1), (1, 0), (101, 1), (1, 101)] {
            XCTAssertThrowsError(try mac.setRetentionLimits(site: "demo", shared: s, backups: l))
        }
        XCTAssertEqual(try usage().sharedLimit, 3)
        XCTAssertEqual(try usage().backupLimit, 4)
    }

    func testOtherLocalSchemasDoNotBlockCleanupButUnownedSiteDataDoes() throws {
        try chain(2)
        try directory(mac.layout.data.appending(path: "mysql"))
        try directory(mac.layout.data.appending(path: "lw_other"))
        try encode(Accounts(admin: "test", monitor: "test", sites: ["other": "test"]), to: mac.layout.account)
        XCTAssertNil(try usage().deferred)
        try directory(mac.layout.data.appending(path: "lw_demo"))
        XCTAssertNotNil(try usage().deferred)
        XCTAssertThrowsError(try mac.prune(site: "demo"))
    }

    func testActiveLocalOperationDefersCleanupWithoutTouchingFiles() throws {
        try chain(2)
        try mac.setRetentionLimits(site: "demo", shared: 1, backups: 2)
        try mac.confirmSharedPruning(true)
        try mac.locked {
            XCTAssertThrowsError(try mac.prune(site: "demo")) {
                XCTAssertEqual($0.localizedDescription, coreText("stack.another-operation-using-local-database"))
            }
        }
        XCTAssertTrue(try store.scan().pruned.isEmpty)
    }

    func testDryRunMigrationSelectedGenerationAndRollbackSwitch() throws {
        try chain(10)
        let oldHistory = try store.scan()
        let manifest = store.folder.appending(path: "g2.json")
        let original = try Data(contentsOf: manifest)
        try store.write(GenerationState(generation: "g1", selectedHistory: oldHistory.fingerprint))
        XCTAssertNil(try mac.retentionOverview().confirmation)
        let preview = try usage()
        XCTAssertNil(preview.deferred)
        XCTAssertEqual(Set(preview.candidates), ["g2", "g3"])
        let reclaimable = try ["g2", "g3"].reduce(UInt64(0)) { try $0 + fileDigest(store.archive($1)).size }
        XCTAssertEqual(preview.reclaimableBytes, reclaimable)
        try mac.prune(site: "demo")
        XCTAssertEqual(try usage().archives, 10)
        try mac.confirmSharedPruning(true)
        let confirmation = try XCTUnwrap(mac.retentionOverview().confirmation)
        XCTAssertEqual(confirmation.version, LocalStack.version)
        XCTAssertFalse(confirmation.build.isEmpty)
        XCTAssertFalse(confirmation.host.isEmpty)
        try mac.prune(site: "demo")
        let history = try store.scan()
        XCTAssertTrue(history.issues.isEmpty)
        XCTAssertEqual(history.fingerprint, oldHistory.fingerprint)
        XCTAssertEqual(history.pruned, ["g2", "g3"])
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertEqual(try usage().archives, 8)
        XCTAssertEqual(try usage().archiveBytes, preview.archiveBytes - reclaimable)
        XCTAssertThrowsError(try mac.restore(site: "demo", generation: "g2")) {
            XCTAssertEqual($0.localizedDescription, coreText("retention.pruned-generation", "g2"))
        }
        try mac.confirmSharedPruning(false)
        try mac.setRetentionLimits(site: "demo", shared: 1, backups: 2)
        try mac.prune(site: "demo")
        XCTAssertEqual(try store.scan().pruned, history.pruned)
    }

    func testBranchPendingConflictAndBothSupersededPaths() throws {
        try chain(2)
        try add("branch", parent: "g1")
        try mac.setRetentionLimits(site: "demo", shared: 2, backups: 1)
        try mac.confirmSharedPruning(true)
        XCTAssertNotNil(try usage().deferred)
        XCTAssertThrowsError(try mac.prune(site: "demo"))
        let merge = try add("merge", parent: "g2", supersedes: ["branch"])
        XCTAssertEqual(try usage().candidates, ["g1"])
        let pending = Generation(site: merge.site, database: merge.database, id: UUID().uuidString.lowercased(),
            parent: merge.id, sha256: merge.sha256, size: merge.size, createdAt: Date(), host: merge.host,
            product: merge.product, version: merge.version, appVersion: merge.appVersion, complete: true,
            creationId: store.site.creationId)
        try store.write(GenerationState(pending: pending))
        XCTAssertEqual(try usage().deferred, coreText("stack.save-incomplete-retry-save"))
        XCTAssertThrowsError(try mac.prune(site: "demo"))
        try store.write(GenerationState())
        let conflict = store.folder.appending(path: "Google Drive conflict copy")
        try save("x", to: conflict)
        XCTAssertNotNil(try usage().deferred)
        try removeIfPresent(conflict)
        try mac.prune(site: "demo")
        XCTAssertEqual(try store.scan().pruned, ["g1"])
        for id in ["merge", "g2", "branch"] { XCTAssertNoThrow(try store.verified(id)) }
    }

    func testIncompleteFilesMarkerArrivalOrdersAndInterruptedCleanupRetry() throws {
        try chain(4)
        try mac.setRetentionLimits(site: "demo", shared: 2, backups: 1)
        try mac.confirmSharedPruning(true)
        let first = try store.verified("g1")
        let archive = try Data(contentsOf: store.archive("g1"))
        try removeIfPresent(store.archive("g1"))
        XCTAssertNotNil(try usage().deferred)
        try store.createMarker(first)
        XCTAssertTrue(try store.scan().issues.isEmpty)
        XCTAssertEqual(try store.scan().pruned, ["g1"])
        try archive.write(to: store.archive("g1"))
        XCTAssertNotNil(try usage().deferred) // marker arrived ahead of deletion on a different Mac
        XCTAssertThrowsError(try mac.prune(site: "demo"))
        try encode(first.pruningMarker, to: store.pruningIntent) // origin interrupted after creating marker
        try mac.prune(site: "demo")
        try mac.prune(site: "demo")
        XCTAssertEqual(try store.scan().pruned, ["g1", "g2"])
        XCTAssertTrue(try store.scan().issues.isEmpty)
        try save("orphan", to: store.archive("orphan"))
        XCTAssertNotNil(try usage().deferred)
        try removeIfPresent(store.archive("orphan"))
        try save("corrupt marker", to: store.folder.appending(path: first.pruningMarker))
        XCTAssertNotNil(try usage().deferred)
    }

    func testMarkerMustMatchManifestAndCannotReplaceHeadArchive() throws {
        try chain(2)
        let first = try store.verified("g1")
        let wrong = store.folder.appending(path: "g1.999.\(first.sha256).pruned")
        try Data().write(to: wrong)
        try removeIfPresent(store.archive("g1"))
        XCTAssertFalse(try store.scan().issues.isEmpty)
        XCTAssertNotNil(try usage().deferred)
        try removeIfPresent(wrong)
        try store.createMarker(first)
        XCTAssertTrue(try store.scan().issues.isEmpty)
        let head = try store.verified("g2")
        try store.createMarker(head)
        try removeIfPresent(store.archive("g2"))
        let history = try store.scan()
        XCTAssertTrue(history.issues.contains(coreText("retention.pruned-head", "g2")))
        guard case .blocked = history.decision(GenerationState(), databaseExists: false) else {
            return XCTFail("A head with no restorable archive must block startup")
        }
        XCTAssertThrowsError(try mac.prune(site: "demo"))
    }

    func testInterruptedIndependentOriginsCanFinishWithoutWaitingOnEachOther() throws {
        try chain(5)
        try mac.setRetentionLimits(site: "demo", shared: 2, backups: 1)
        try mac.confirmSharedPruning(true)
        let b = try makeMac("second")
        let peer = GenerationStore(site: store.site, settings: store.settings, layout: b.layout)
        let one = try store.verified("g1"), two = try peer.verified("g2")
        try encode(one.pruningMarker, to: store.pruningIntent)
        try encode(two.pruningMarker, to: peer.pruningIntent)
        try store.createMarker(one)
        try peer.createMarker(two)
        XCTAssertEqual(try usage().candidates, ["g1"])
        XCTAssertEqual(try usage(b).candidates, ["g2"])
        try mac.prune(site: "demo")
        XCTAssertNotNil(try usage().deferred)
        try b.prune(site: "demo")
        XCTAssertEqual(try store.scan().pruned, ["g1", "g2", "g3"])
        XCTAssertTrue(try store.scan().issues.isEmpty)
    }

    func testConcurrentMacsKeepHeadAndRetainedRange() throws {
        try chain(9)
        let a = try XCTUnwrap(mac)
        let b = try makeMac("mac-b")
        try a.setRetentionLimits(site: "demo", shared: 3, backups: 2)
        try a.confirmSharedPruning(true)
        try concurrentlyPrune(a, b)
        XCTAssertTrue(try store.scan().issues.isEmpty)
        XCTAssertEqual(try store.scan().heads, ["g9"])
        XCTAssertEqual(try usage().pruned, 6)
        for id in ["g7", "g8", "g9"] { XCTAssertNoThrow(try store.verified(id)) }
    }

    func testIndependentCloudReplicasCreateIdenticalMarkersAndPreserveRetainedDumps() throws {
        try chain(6)
        try mac.setRetentionLimits(site: "demo", shared: 2, backups: 2)
        try mac.confirmSharedPruning(true)
        let replica = root.appending(path: "replica")
        let b = try makeMac("second")
        try fs.copyItem(at: shared, to: replica)
        let settings = Settings(sharedRoot: replica, brewPrefix: root, sitePort: 19080, healthPort: 19079)
        try encode(settings, to: b.layout.settings)
        let peer = GenerationStore(site: store.site, settings: settings, layout: b.layout)
        try concurrentlyPrune(mac, b)
        let names = try fs.contentsOfDirectory(atPath: store.folder.path)
        XCTAssertEqual(Set(names), Set(try fs.contentsOfDirectory(atPath: peer.folder.path)))
        for name in names {
            XCTAssertEqual(try Data(contentsOf: store.folder.appending(path: name)), try Data(contentsOf: peer.folder.appending(path: name)))
        }
        let original = try XCTUnwrap(names.first(where: { $0.hasSuffix(".pruned") }))
        try fs.copyItem(at: peer.folder.appending(path: original),
                        to: peer.folder.appending(path: String(original.dropLast(7)) + " (1).pruned"))
        XCTAssertTrue(try peer.scan().issues.isEmpty)
        XCTAssertNotNil(try usage(b).deferred)
        for current in [try XCTUnwrap(store), peer] {
            XCTAssertEqual(try current.scan().heads, ["g6"])
            XCTAssertEqual(try current.scan().pruned.count, 4)
            for id in ["g5", "g6"] {
                XCTAssertNoThrow(try current.verified(id))
                let sql = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-dc", current.archive(id).path])
                XCTAssertTrue(sql.ok)
                XCTAssertTrue(sql.text.contains("SELECT '\(id)';"))
            }
        }
    }

    private func concurrentlyPrune(_ a: LocalStack, _ b: LocalStack) throws {
        let ready = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        let done = DispatchGroup()
        for stack in [a, b] {
            DispatchQueue.global().async(group: done) {
                ready.signal()
                go.wait()
                do { try stack.prune(site: "demo") }
                catch { XCTFail(error.localizedDescription) }
            }
        }
        ready.wait()
        ready.wait()
        go.signal()
        go.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
    }

    @discardableResult private func backup(_ day: Int, protected: Bool = false) throws -> String {
        let name = "restore-\(UUID())"
        let folder = mac.layout.backups.appending(path: name)
        try directory(folder)
        try save("test bytes", to: folder.appending(path: "data"))
        let tx = RestoreTransaction(site: "demo", candidate: name, originalInode: try mac.inode(folder), candidateInode: 1,
            state: GenerationState(creationId: store.site.creationId), backupDate: Date(timeIntervalSince1970: Double(day)),
            protectBackup: protected)
        try mac.recordBackup(tx)
        return name
    }

    func testBackupProtectionJournalsLegacyUnknownAndOldestFirst() throws {
        let first = try backup(1), second = try backup(2), third = try backup(3), protected = try backup(0, protected: true)
        let unknown = "restore-\(UUID())"
        for name in [unknown, "detached-demo", "failed-demo", "deleted-demo", "copy-wp-config.php"] {
            try directory(mac.layout.backups.appending(path: name))
        }
        try save("legacy", to: mac.layout.backups.appending(path: unknown + "/data"))
        XCTAssertEqual(try mac.retentionOverview().unidentified, [unknown])
        XCTAssertEqual(try mac.retentionOverview().unidentifiedBytes, 6)
        XCTAssertEqual(try usage().backupBytes, 40)
        let parent = RestoreTransaction(site: "demo", candidate: first, originalInode: 1, candidateInode: 2,
                                       state: GenerationState())
        let child = RestoreTransaction(site: "other", candidate: second, originalInode: 2, candidateInode: 3,
                                       state: GenerationState(), inheritedJournals: [mac.restoreFile.lastPathComponent])
        let childFile = mac.layout.state.appending(path: ".\(second).json")
        try encode(parent, to: mac.restoreFile)
        try encode(child, to: childFile)
        XCTAssertThrowsError(try mac.prune(site: "demo"))
        XCTAssertTrue(try usage().backupCandidates.isEmpty)
        try removeIfPresent(mac.restoreFile)
        XCTAssertNotNil(try usage().deferred)
        try removeIfPresent(childFile)
        XCTAssertEqual(try usage().backupCandidates, [first])
        try mac.prune(site: "demo")
        let remaining = try fs.contentsOfDirectory(atPath: mac.layout.backups.path)
        XCTAssertEqual(Set(remaining), [second, third, protected, unknown, "detached-demo", "failed-demo", "deleted-demo", "copy-wp-config.php"])
    }
}
