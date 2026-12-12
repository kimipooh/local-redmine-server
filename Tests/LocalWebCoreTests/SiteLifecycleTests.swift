import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class SiteLifecycleTests: XCTestCase {
    func testDeletionRefusesUnverifiedAdminWebBeforeChangingRegistration() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "example", kind: .staticSite)
            let before = try Data(contentsOf: settings.sites)
            let runtime = Layout(root: stack.layout.run.appending(path: "db-admin"))
            try directory(runtime.run, privateAccess: true)
            let pid = runtime.pid("php-fpm")
            try save("unconfirmed", to: pid)
            XCTAssertThrowsError(try stack.deleteSite(id: "example"))
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            XCTAssertEqual(try String(contentsOf: pid, encoding: .utf8), "unconfirmed")
            XCTAssertTrue(try stack.deletionFiles().entries.isEmpty)
            try encode(ServiceRecord(process: nil, transition: .starting), to: runtime.record("php-fpm"))
            XCTAssertThrowsError(try stack.stopDatabaseAdmin())
            XCTAssertEqual(try String(contentsOf: pid, encoding: .utf8), "unconfirmed")
        }
    }

    func testSiteWritesPreserveUnknownRegistrationFields() throws {
        try withFixture { stack, settings in
            try stack.addSite(id: "original", path: "original", kind: .php, php: "8.3", database: false)
            var rows = try registrations(settings)
            rows[0]["future"] = ["nested": [true, false]]
            try writeRegistrations(rows, settings)
            let original = rows[0] as NSDictionary

            try stack.createSite(id: "created", kind: .staticSite)
            rows = try registrations(settings)
            XCTAssertEqual(rows[0] as NSDictionary, original)
            rows[1]["future"] = "created field"
            try writeRegistrations(rows, settings)

            try stack.addSite(id: "added", path: "added", kind: .staticSite, php: nil, database: false)
            rows = try registrations(settings)
            XCTAssertEqual(rows[0] as NSDictionary, original)
            XCTAssertEqual(rows[1]["future"] as? String, "created field")
            let php = settings.formula("php@8.6")
            try executable(php.appending(path: "sbin/php-fpm"), "printf 'PHP 8.6.99 (fpm-fcgi)\\n'")
            try executable(php.appending(path: "bin/php"), "printf '8.6.99'")
            try stack.setPHP(site: "original", series: "8.6")
            rows = try registrations(settings)
            XCTAssertEqual(rows[0]["php"] as? String, "8.6")
            XCTAssertEqual(rows[0]["future"] as? [String: [Bool]], ["nested": [true, false]])
            XCTAssertEqual(rows[1]["future"] as? String, "created field")

            XCTAssertNil(try stack.deleteSite(id: "original"))
            rows = try registrations(settings)
            XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ["created", "added"])
            XCTAssertEqual(rows[0]["future"] as? String, "created field")
        }
    }

    func testRegistryRereadsBeforeMutationAndRejectsReplacedOrMissingRows() throws {
        try withFixture { stack, settings in
            try stack.addSite(id: "target", path: "target", kind: .php, php: "8.3", database: false)
            try stack.createSite(id: "other", kind: .staticSite)
            var rows = try registrations(settings)
            rows[0]["targetField"] = NSNull()
            try writeRegistrations(rows, settings)
            let expected = try SiteRegistry(settings).registration(at: 0)
            rows[1]["name"] = "Synced"
            rows[1]["future"] = "edited concurrently"
            rows.append(["id": "new", "path": "new", "name": "Added", "kind": "static", "future": [1, 2]])
            try writeRegistrations(rows, settings)
            try SiteRegistry.apply(.setPHP("8.6", matching: expected), id: "target", in: settings)
            var updated = try registrations(settings)
            XCTAssertEqual(updated[0]["php"] as? String, "8.6")
            XCTAssertTrue(updated[0]["targetField"] is NSNull)
            XCTAssertEqual(updated[1] as NSDictionary, rows[1] as NSDictionary)
            XCTAssertEqual(updated[2] as NSDictionary, rows[2] as NSDictionary)

            let changed = try SiteRegistry(settings).registration(at: 0)
            updated.removeFirst()
            try writeRegistrations(updated, settings)
            var unchanged = try Data(contentsOf: settings.sites)
            XCTAssertThrowsError(try SiteRegistry.apply(.remove(changed), id: "target", in: settings))
            XCTAssertEqual(try Data(contentsOf: settings.sites), unchanged)

            rows[0]["php"] = "8.6"
            rows[0]["targetField"] = "replaced with same typed fields"
            updated.append(rows[0])
            try writeRegistrations(updated, settings)
            unchanged = try Data(contentsOf: settings.sites)
            XCTAssertThrowsError(try SiteRegistry.apply(.remove(changed), id: "target", in: settings))
            XCTAssertThrowsError(try SiteRegistry.apply(.setPHP("8.3", matching: changed), id: "target", in: settings))
            XCTAssertThrowsError(try SiteRegistry.apply(.add(changed), id: "target", in: settings))
            XCTAssertEqual(try Data(contentsOf: settings.sites), unchanged)

            try save("{invalid", to: settings.sites)
            XCTAssertThrowsError(try SiteRegistry.apply(.add(changed), id: "target", in: settings))
            XCTAssertEqual(try String(contentsOf: settings.sites, encoding: .utf8), "{invalid")
            try fs.removeItem(at: settings.sites)
            XCTAssertThrowsError(try SiteRegistry.apply(.add(changed), id: "target", in: settings))
            XCTAssertTrue(entryIsMissing(settings.sites))
        }
    }

    func testPHPDatabaseLifecycleArchivesGenerationsAndRecreatesInSameFolder() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", path: "group/demo", kind: .php, php: "8.3", database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            XCTAssertEqual(site.createdFolder, true)
            let connection = try XCTUnwrap(stack.siteDatabaseConnection(id: site.id))
            XCTAssertEqual(connection.database, "lw_demo")
            XCTAssertEqual(connection.host, "localhost:\(connection.socket)")
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            XCTAssertTrue(try store.state().unsaved)
            try directory(store.folder)
            try save("fixture", to: store.folder.appending(path: "fixture"))
            let otherGenerations = settings.dumps.appending(path: "other")
            try directory(otherGenerations)

            let plan = try stack.siteDeletionPlan(id: site.id)
            XCTAssertTrue(plan.canTrashFolder)
            XCTAssertTrue(plan.keeps.contains { $0.contains("deleted-site-generations/") })
            XCTAssertTrue(plan.keeps.contains { $0.contains("backups/") })
            XCTAssertTrue(plan.keeps.contains { $0.contains("group/demo（アプリが作成。チェックするとゴミ箱へ移動）") })
            XCTAssertTrue(fs.fileExists(atPath: store.folder.path))
            XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true, confirmedPlan: plan))
            try stack.deleteSite(id: site.id, confirmedPlan: plan)

            let archives = settings.sharedRoot.appending(path: "deleted-site-generations")
            let archive = try XCTUnwrap(fs.contentsOfDirectory(at: archives, includingPropertiesForKeys: nil).first)
            XCTAssertTrue(archive.lastPathComponent.hasPrefix("demo-"))
            XCTAssertTrue(fs.fileExists(atPath: archive.appending(path: "fixture").path))
            XCTAssertTrue(fs.fileExists(atPath: otherGenerations.path))
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).count, 1)
            XCTAssertTrue(entryIsMissing(store.folder))
            XCTAssertTrue(entryIsMissing(store.stateFile))
            XCTAssertTrue(entryIsMissing(siteConfig(site.id, layout: stack.layout)))
            XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
            XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
            XCTAssertTrue(try stack.readSites(settings).isEmpty)

            try stack.createSite(id: site.id, path: site.path, kind: .php, database: true, existingFolder: true)
            XCTAssertNil(try stack.readSites(settings).first?.createdFolder)
            let newConnection = try XCTUnwrap(stack.siteDatabaseConnection(id: site.id))
            XCTAssertTrue(newConnection.password != connection.password)
            XCTAssertTrue(try store.scan().records.isEmpty)
        }
    }

    func testExistingFoldersArePreservedAndCreatedFoldersMayBeTrashed() throws {
        try withFixture { stack, settings in
            let existing = settings.htdocs.appending(path: "existing")
            try directory(existing)
            let index = existing.appending(path: "index.html")
            try save("fixture", to: index)
            try stack.createSite(id: "example", path: "existing", kind: .staticSite, existingFolder: true)
            let plan = try stack.siteDeletionPlan(id: "example", deleteFolder: true)
            XCTAssertFalse(plan.canTrashFolder)
            XCTAssertTrue(plan.keeps.contains { $0.contains("existing（利用者が指定したフォルダのため残します）") })
            try stack.deleteSite(id: "example", deleteFolder: true) { _ in
                XCTFail("既存フォルダはゴミ箱へ移さない")
                return nil
            }
            XCTAssertTrue(fs.fileExists(atPath: index.path))

            try stack.createSite(id: "demo", kind: .staticSite)
            let folder = settings.htdocs.appending(path: "demo")
            let trashed = stack.layout.backups.appending(path: "trashed-folder")
            try stack.deleteSite(id: "demo", deleteFolder: true) { source in
                XCTAssertEqual(source.path, folder.path)
                try fs.moveItem(at: source, to: trashed)
                return trashed
            }
            XCTAssertTrue(entryIsMissing(folder))
            XCTAssertTrue(fs.fileExists(atPath: trashed.path))
            try stack.createSite(id: "demo", kind: .staticSite)
        }
    }

    func testExistingWordPressFolderStaysByDefaultAndOnlySelectedFolderIsTrashed() throws {
        try withFixture { stack, settings in
            let folder = settings.htdocs.appending(path: "group/blog")
            try directory(folder)
            let marker = folder.appending(path: "wp-load.php")
            try save("WordPress fixture", to: marker)
            try stack.createSite(id: "other", kind: .php, database: true)
            let other = try XCTUnwrap(stack.readSites(settings).first)
            let otherFolder = settings.htdocs.appending(path: other.path)
            let otherIdentity = try FolderIdentity(otherFolder)
            let otherConnection = try XCTUnwrap(stack.siteDatabaseConnection(id: other.id))

            for deleteFolder in [false, true] {
                try stack.addSite(id: "demo", path: "group/blog", kind: .wordpress, php: "8.3", database: false)
                XCTAssertNil(try stack.readSites(settings).last?.createdFolder)
                let plan = try stack.siteDeletionPlan(id: "demo", deleteFolder: deleteFolder)
                XCTAssertTrue(plan.isWordPress && plan.canTrashFolder)
                XCTAssertEqual(plan.removes.contains { $0.contains(folder.path) }, deleteFolder)
                let target = stack.layout.backups.appending(path: "trash-fixture")
                let result = try stack.deleteSite(id: "demo", deleteFolder: deleteFolder, confirmedPlan: plan) { source in
                    XCTAssertTrue(deleteFolder)
                    XCTAssertEqual(source.path, folder.path)
                    try fs.moveItem(at: source, to: target)
                    return target
                }
                XCTAssertTrue(result?.contains(deleteFolder ? "ゴミ箱に移しました" : "元の場所に残しました") == true)
                XCTAssertEqual(entryIsMissing(folder), deleteFolder)
                XCTAssertEqual(try String(contentsOf: deleteFolder ? target.appending(path: marker.lastPathComponent) : marker,
                                          encoding: .utf8), "WordPress fixture")
                XCTAssertEqual(try stack.readSites(settings), [other])
                XCTAssertEqual(try FolderIdentity(otherFolder), otherIdentity)
                XCTAssertEqual(try stack.siteDatabaseConnection(id: other.id)?.password, otherConnection.password)
                XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_other")))
            }
        }
    }

    func testWordPressNonRegularMarkersAndMissingFolderHaveDistinctReasons() throws {
        try withFixture { stack, settings in
            let folder = settings.htdocs.appending(path: "blog")
            let site = Site(id: "demo", name: "Demo", path: "blog", kind: .wordpress, database: nil, php: "8.3")
            let unrelated = settings.htdocs.appending(path: "not-a-wordpress-marker")
            try save("fixture", to: unrelated)
            for missing in [true, false] {
                try encode([site], to: settings.sites)
                if !missing {
                    try directory(folder.appending(path: "wp-config.php"))
                    try fs.createSymbolicLink(at: folder.appending(path: "wp-load.php"), withDestinationURL: unrelated)
                }
                let plan = try stack.siteDeletionPlan(id: "demo", deleteFolder: true)
                XCTAssertTrue(plan.isWordPress)
                XCTAssertFalse(plan.canTrashFolder)
                let reason = missing ? "フォルダが存在しません" : "WordPress のフォルダと確認できません"
                XCTAssertTrue(plan.keeps.contains { $0.contains(reason) })
                let result = try stack.deleteSite(id: "demo", deleteFolder: true, confirmedPlan: plan) { _ in
                    XCTFail("An ineligible folder was sent to the Trash")
                    return nil
                }
                XCTAssertTrue(result?.contains(reason) == true)
                XCTAssertTrue(try stack.readSites(settings).isEmpty)
                XCTAssertEqual(entryIsMissing(folder), missing)
            }
        }
    }

    func testWordPressDeletionPlanRejectsInvalidRegistrations() throws {
        let invalidPaths = ["", ".", "..", "blog", "blog", "blog/child", "alias", "alias/child"]
        let peerPaths: [String?] = [nil, nil, nil, "blog", "blog/child", "blog", nil, nil]
        for (index, path) in invalidPaths.enumerated() {
            try withFixture { stack, settings in
                let actual = settings.htdocs.appending(path: "blog")
                let child = actual.appending(path: "child")
                try directory(child)
                let marker = child.appending(path: "wp-config.php")
                try save("fixture", to: marker)
                let link = settings.htdocs.appending(path: "alias")
                try fs.createSymbolicLink(at: link, withDestinationURL: actual)
                let token = stack.layout.state.appending(path: ".delete-plan-demo.json")
                if index.isMultiple(of: 2) {
                    try encode([Site(id: "demo", name: "Demo", path: "blog", kind: .wordpress, database: nil, php: "8.3")],
                               to: settings.sites)
                    _ = try stack.siteDeletionPlan(id: "demo", remember: true)
                }
                let tokenBefore = try? Data(contentsOf: token)
                let foldersBefore = try [settings.htdocs, actual, child].map(FolderIdentity.init)
                let demo = Site(id: "demo", name: "Demo", path: path, kind: .wordpress, database: nil, php: "8.3")
                let registrations = peerPaths[index].map {
                    [demo, Site(id: "peer", name: "Peer", path: $0, kind: .staticSite, database: nil, php: nil)]
                } ?? [demo]
                try encode(registrations, to: settings.sites)
                let registryBefore = try Data(contentsOf: settings.sites)
                let stateBefore = Set(try fs.contentsOfDirectory(atPath: stack.layout.state.path))
                let expected: [String] = index < 3 ? ["htdocs"] : index < 6 ? ["demo", "peer"] : ["demo"]
                for deleteFolder in [false, true] {
                    for language in ["ja", "en"] {
                        try Localization.$languageOverride.withValue(language) {
                            XCTAssertThrowsError(try stack.siteDeletionPlan(id: "demo", deleteFolder: deleteFolder)) { error in
                                XCTAssertTrue(expected.allSatisfy { error.localizedDescription.contains($0) }, error.localizedDescription)
                            }
                        }
                    }
                    XCTAssertEqual(try Data(contentsOf: settings.sites), registryBefore)
                    XCTAssertEqual(try? Data(contentsOf: token), tokenBefore)
                    XCTAssertEqual(Set(try fs.contentsOfDirectory(atPath: stack.layout.state.path)), stateBefore)
                    XCTAssertEqual(try [settings.htdocs, actual, child].map(FolderIdentity.init), foldersBefore)
                    XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: link.path), actual.path)
                    XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "fixture")
                }
            }
        }
    }

    func testWordPressOwnedFolderMayMoveWithoutMarkersAndOldPlanRequiresReview() throws {
        try withFixture { stack, settings in
            let folder = settings.htdocs.appending(path: "blog")
            try directory(folder)
            let site = Site(id: "demo", name: "Demo", path: "blog", kind: .wordpress, database: nil,
                            php: "8.3", createdFolder: true, folderIdentity: try FolderIdentity(folder))
            try encode([site], to: settings.sites)
            let plan = try stack.siteDeletionPlan(id: "demo", deleteFolder: true)
            XCTAssertTrue(plan.canTrashFolder)
            var oldJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
            var conditions = try XCTUnwrap(oldJSON["conditions"] as? [String: Any])
            XCTAssertNotNil(conditions.removeValue(forKey: "wordpressTrash"))
            oldJSON["conditions"] = conditions
            let old = try JSONDecoder().decode(SiteDeletionPlan.self, from: JSONSerialization.data(withJSONObject: oldJSON))
            XCTAssertThrowsError(try stack.deleteSite(id: "demo", deleteFolder: true, confirmedPlan: old) { _ in
                XCTFail("An old WordPress plan should require a fresh review")
                return nil
            }) { XCTAssertTrue($0.localizedDescription.contains("開き直し")) }
            let target = stack.layout.backups.appending(path: "trash-fixture")
            try stack.deleteSite(id: "demo", deleteFolder: true, confirmedPlan: plan) { source in
                try fs.moveItem(at: source, to: target)
                return target
            }
            XCTAssertTrue(entryIsMissing(folder))
            XCTAssertEqual(try FolderIdentity(target), site.folderIdentity)
        }
    }

    func testWordPressTrashFailureReportsRollbackAndAllowsRetry() throws {
        try withFixture { stack, settings in
            let setup = WordPressSetup(username: "admin", email: "admin@example.com", password: UUID().uuidString)
            try stack.createSite(id: "blog", kind: .wordpress, php: "8.3", wordpress: setup)
            var site = try XCTUnwrap(stack.readSites(settings).first)
            site.createdFolder = nil
            site.folderIdentity = nil
            try encode([site], to: settings.sites)
            let folder = settings.htdocs.appending(path: site.path)
            let identity = try FolderIdentity(folder)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            let generation = store.folder.appending(path: "fixture")
            try directory(store.folder)
            try save("saved history", to: generation)
            for (language, reason, period, recovery) in [
                ("ja", "ゴミ箱の試験エラー", "。", "サイトの登録は残っており、フォルダは元の場所にあります。エラーの原因を解消してから、サイトの削除をやり直せます。"),
                ("en", "Trash test error", ".", " The site registration remains and the folder is in its original location. Resolve the error and try deleting the site again."),
            ] {
                for sourceEnding in ["", period, period + " "] {
                    try Localization.$languageOverride.withValue(language) {
                        let plan = try stack.siteDeletionPlan(id: site.id, deleteFolder: true)
                        XCTAssertTrue(plan.canTrashFolder)
                        XCTAssertTrue(plan.removes.contains { $0.contains("lw_blog") })
                        XCTAssertTrue(plan.keeps.contains { $0.contains("backups/") })
                        XCTAssertTrue(plan.keeps.contains { $0.contains("deleted-site-generations/") })
                        XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true, confirmedPlan: plan) { _ in
                            throw LocalWebError(reason + sourceEnding)
                        }) { error in
                            XCTAssertEqual(error.localizedDescription, reason + period + recovery)
                        }
                    }
                }
            }
            XCTAssertEqual(try stack.readSites(settings), [site])
            XCTAssertEqual(try FolderIdentity(folder), identity)
            XCTAssertEqual(try String(contentsOf: generation, encoding: .utf8), "saved history")
            XCTAssertNotNil(try stack.siteDatabaseConnection(id: site.id))
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_blog")))
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_blog-user")))
            XCTAssertEqual(try stack.interruptedDeletions(), [site.id])
            let retry = try stack.siteDeletionPlan(id: site.id, deleteFolder: true)
            let target = stack.layout.backups.appending(path: "trash-fixture")
            try stack.deleteSite(id: site.id, deleteFolder: true, confirmedPlan: retry) { source in
                try fs.moveItem(at: source, to: target)
                return target
            }
            XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
            XCTAssertEqual(try FolderIdentity(target), identity)
        }
    }

    func testResumedWordPressTrashFailureReportsWhatCompletedAndAllowsRetryOrDiscard() throws {
        for discard in [false, true] {
            try withFixture { stack, settings in
                let folder = settings.htdocs.appending(path: "blog")
                try directory(folder)
                try save("fixture", to: folder.appending(path: "wp-config.php"))
                try stack.addSite(id: "blog", path: "blog", kind: .wordpress, php: "8.3", database: false)
                try stack.createSite(id: "other", kind: .staticSite)
                let other = try XCTUnwrap(stack.readSites(settings).first { $0.id == "other" })
                let otherFolder = settings.htdocs.appending(path: other.path)
                let otherIdentity = try FolderIdentity(otherFolder)
                let marker = otherFolder.appending(path: "marker.txt")
                try save("other site", to: marker)
                let identity = try FolderIdentity(folder)
                let target = stack.layout.backups.appending(path: "trash-fixture")

                let initial = try stack.siteDeletionPlan(id: "blog", deleteFolder: true)
                XCTAssertThrowsError(try stack.deleteSite(id: "blog", deleteFolder: true, confirmedPlan: initial) { _ in
                    throw LocalWebError("Initial trash failure")
                })
                XCTAssertTrue(try stack.readSites(settings).contains { $0.id == "blog" })
                XCTAssertEqual(try stack.interruptedDeletions(), ["blog"])

                for (language, reason, period, detail) in [
                    ("ja", "ゴミ箱の試験エラー", "。", "サイトの登録は削除済みです。フォルダは元の場所に残っています。エラーの原因を解消してから「削除を完了」でやり直せます。フォルダを残す場合は「中断記録を破棄」を選んでください。"),
                    ("en", "Trash test error", ".", " The site registration has been removed. The folder remains in its original location. Resolve the error and retry with Finish Deletion. To keep the folder, choose Discard Interruption Record."),
                ] {
                    for ending in ["", period, period + " "] {
                        try Localization.$languageOverride.withValue(language) {
                            let review = try stack.resumeDeletionPlan(id: "blog")
                            let token = try XCTUnwrap(review.token)
                            XCTAssertThrowsError(try stack.resumeDeletion(id: "blog", planToken: token) { source in
                                XCTAssertEqual(source, folder)
                                throw LocalWebError(reason + ending)
                            }) { error in
                                XCTAssertEqual(error.localizedDescription, reason + period + detail)
                            }
                        }
                        XCTAssertEqual(try stack.readSites(settings), [other])
                        XCTAssertEqual(try FolderIdentity(folder), identity)
                        XCTAssertTrue(entryIsMissing(target))
                        XCTAssertEqual(try stack.interruptedDeletions(), ["blog"])
                    }
                }

                let review = try stack.resumeDeletionPlan(id: "blog")
                let token = try XCTUnwrap(review.token)
                if discard {
                    try stack.discardDeletionRecord(id: "blog", planToken: token)
                    XCTAssertEqual(try FolderIdentity(folder), identity)
                    XCTAssertTrue(entryIsMissing(target))
                } else {
                    try stack.resumeDeletion(id: "blog", planToken: token) { source in
                        try fs.moveItem(at: source, to: target)
                        return target
                    }
                    XCTAssertTrue(entryIsMissing(folder))
                    XCTAssertEqual(try FolderIdentity(target), identity)
                }
                XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
                XCTAssertEqual(try stack.readSites(settings), [other])
                XCTAssertEqual(try FolderIdentity(otherFolder), otherIdentity)
                XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "other site")
            }
        }
    }

    func testResumedWordPressTrashFailureReportsOnlyVerifiedState() throws {
        for (registryReadable, folderRemains) in [(true, false), (false, true), (false, false)] {
            try withFixture { stack, settings in
                let folder = settings.htdocs.appending(path: "blog")
                try directory(folder)
                try save("fixture", to: folder.appending(path: "wp-config.php"))
                try stack.addSite(id: "blog", path: "blog", kind: .wordpress, php: "8.3", database: false)
                let plan = try stack.siteDeletionPlan(id: "blog", deleteFolder: true)
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "before-trash" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: "blog", deleteFolder: true, confirmedPlan: plan)) {
                    XCTAssertTrue($0 is DeletionInterruption)
                }

                try Localization.$languageOverride.withValue("en") {
                    XCTAssertThrowsError(try stack.resumeDeletion(id: "blog") { source in
                        if !registryReadable { try save("invalid registry", to: settings.sites) }
                        if !folderRemains {
                            try fs.moveItem(at: source, to: stack.layout.backups.appending(path: "trash-fixture"))
                        }
                        throw LocalWebError("Trash test error.")
                    }) { error in
                        let message = error.localizedDescription
                        XCTAssertTrue(message.hasPrefix("Trash test error."))
                        XCTAssertEqual(message.contains("The site registration has been removed"), registryReadable)
                        XCTAssertEqual(message.contains("The folder remains in its original location"), folderRemains)
                        if !registryReadable && !folderRemains { XCTAssertEqual(message, "Trash test error.") }
                    }
                }
            }
        }
    }

    func testWordPressConfigurationUsesLocalCredentialsAndPasswordStdin() throws {
        try withFixture { stack, settings in
            let setup = WordPressSetup(username: "admin", email: "admin@example.com", password: UUID().uuidString)
            let parentConfig = settings.htdocs.appending(path: "wp-config.php")
            try save("parent fixture", to: parentConfig)
            try stack.createSite(id: "blog", kind: .wordpress, php: "8.3", wordpress: setup)
            let config = try String(contentsOf: settings.htdocs.appending(path: "blog/wp-config.php"), encoding: .utf8)
            let connection = try XCTUnwrap(stack.siteDatabaseConnection(id: "blog"))
            XCTAssertTrue(config.contains("getenv('LOCALREDMINE_SITE_CONFIG')"))
            XCTAssertTrue(config.contains("define('DB_HOST', 'localhost:' . $localweb_database['socket']);"))
            XCTAssertFalse(config.contains(connection.password))
            XCTAssertFalse(config.contains(setup.password))
            let salts = config.split(separator: "\n").filter {
                matches(String($0), #"^define\('[A-Z_]+_(KEY|SALT)', '[a-f0-9]{64}'\);$"#)
            }
            XCTAssertEqual(salts.count, 8)
            XCTAssertEqual(Set(salts).count, 8)
            XCTAssertEqual(try String(contentsOf: parentConfig, encoding: .utf8), "parent fixture")
            let trace = try String(contentsOf: stack.layout.root.appending(path: "wp-steps"), encoding: .utf8)
            XCTAssertEqual(trace, "core download\nconfig create\ncore install\noption update\noption update\n")
        }
    }

    func testWordPressInstallFailureRollsBackDatabaseAndOnlyNewFolders() throws {
        try withFixture { stack, settings in
            let setup = WordPressSetup(username: "admin", email: "admin@example.com", password: UUID().uuidString)
            try save("", to: stack.layout.root.appending(path: "fail-wp"))
            let existing = settings.htdocs.appending(path: "existing")
            try directory(existing)
            for existingFolder in [false, true] {
                let path = existingFolder ? "existing" : "created/blog"
                XCTAssertThrowsError(try stack.createSite(id: "blog", path: path, kind: .wordpress,
                                                          existingFolder: existingFolder, wordpress: setup)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("インストールできません"))
                    XCTAssertFalse(error.localizedDescription.contains(setup.password))
                }
                XCTAssertTrue(try stack.readSites(settings).isEmpty)
                XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_blog")))
                XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_blog-user")))
                XCTAssertTrue(entryIsMissing(siteConfig("blog", layout: stack.layout)))
                XCTAssertTrue(entryIsMissing(stack.layout.state.appending(path: "blog.json")))
                XCTAssertNil(try decode(Accounts.self, from: stack.layout.account).sites["blog"])
            }
            let preserved = try XCTUnwrap(fs.contentsOfDirectory(at: stack.layout.backups, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("failed-blog-") })
            XCTAssertFalse(entryIsMissing(preserved.appending(path: "index.php")))
            XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: "created")))
            XCTAssertTrue(fs.fileExists(atPath: existing.appending(path: "index.php").path))
            XCTAssertThrowsError(try stack.createSite(id: "blog", path: "existing", kind: .wordpress,
                                                      existingFolder: true, wordpress: setup)) {
                XCTAssertTrue($0.localizedDescription.contains("空のフォルダ"))
            }
        }
    }

    func testMissingWPCLIAndNetworkFailureLeaveNoRegistration() throws {
        try withFixture { stack, settings in
            let setup = WordPressSetup(username: "admin", email: "admin@example.com", password: UUID().uuidString)
            try save("", to: stack.layout.root.appending(path: "fail-download"))
            XCTAssertThrowsError(try stack.createSite(id: "blog", kind: .wordpress, wordpress: setup)) {
                XCTAssertTrue($0.localizedDescription.contains("ネットワーク接続"))
            }
            try removeIfPresent(settings.brewPrefix.appending(path: "bin/wp"))
            XCTAssertThrowsError(try stack.createSite(id: "blog", kind: .wordpress, wordpress: setup)) {
                XCTAssertTrue($0.localizedDescription.contains("brew install wp-cli"))
            }
            XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: "blog")))
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
        }
    }

    func testPublishedSiteIsBlockedAndDatabaseSharedWithAnotherSiteIsKept() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let other = Site(id: "other", name: "Other", path: "other", kind: .php, database: site.database, php: "8.3")
            try encode([site, other], to: settings.sites)
            try encode(ServiceRecord(process: identity(getpid()), transition: nil, error: nil),
                       to: stack.layout.record("apache"))
            try encode(PublishedSites(sites: ["demo"]), to: stack.publicationFile)

            let plan = try stack.siteDeletionPlan(id: "demo")
            XCTAssertNotNil(plan.blocked)
            XCTAssertTrue(plan.keeps.contains { $0.contains("他サイトでも使用中") })
            XCTAssertThrowsError(try stack.deleteSite(id: "demo"))
            try removeIfPresent(stack.layout.record("apache"))

            try stack.deleteSite(id: "demo")
            XCTAssertTrue(fs.fileExists(atPath: stack.layout.data.appending(path: "lw_demo").path))
            XCTAssertTrue(fs.fileExists(atPath: stack.layout.data.appending(path: "lw_demo-user").path))
            XCTAssertEqual(try stack.readSites(settings).map(\.id), ["other"])
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).isEmpty)
        }
    }

    func testDeleteFailureRestoresRegistrationAndMovedFiles() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            try directory(store.folder)
            try stack.createSite(id: "other", kind: .php, database: true)
            let otherConnection = try XCTUnwrap(stack.siteDatabaseConnection(id: "other"))

            XCTAssertThrowsError(try stack.deleteSite(id: "demo", deleteFolder: true) { _ in
                throw LocalWebError("ゴミ箱の試験エラー。")
            }) { error in
                XCTAssertEqual(error.localizedDescription, "ゴミ箱の試験エラー。「中断した削除」から再開できます")
            }
            XCTAssertEqual(try stack.readSites(settings).map(\.id), ["demo", "other"])
            XCTAssertNotNil(try stack.siteDatabaseConnection(id: "demo"))
            XCTAssertTrue(try store.state().unsaved)
            XCTAssertTrue(fs.fileExists(atPath: store.folder.path))
            XCTAssertTrue(fs.fileExists(atPath: stack.layout.data.appending(path: "lw_demo").path))
            try stack.deleteSite(id: "demo")
            XCTAssertTrue(try stack.siteDatabaseConnection(id: "other")?.password == otherConnection.password)
            XCTAssertTrue(fs.fileExists(atPath: stack.layout.data.appending(path: "lw_other").path))
        }
    }

    func testReplacedFolderIsKeptAndLegacyCreatedFolderRemainsEligible() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .staticSite)
            var site = try XCTUnwrap(stack.readSites(settings).first)
            let folder = settings.htdocs.appending(path: site.path)
            XCTAssertEqual(site.folderIdentity, try FolderIdentity(folder))
            try fs.moveItem(at: folder, to: settings.sharedRoot.appending(path: "original"))
            try directory(folder)
            let plan = try stack.siteDeletionPlan(id: site.id, deleteFolder: true)
            XCTAssertFalse(plan.canTrashFolder)
            XCTAssertTrue(plan.keeps.contains { $0.contains("利用者が置き換えたフォルダ") })
            try stack.deleteSite(id: site.id, deleteFolder: true) { _ in XCTFail("replacement"); return nil }
            XCTAssertFalse(entryIsMissing(folder))
            site.folderIdentity = nil
            try encode([site], to: settings.sites)
            XCTAssertTrue(try stack.siteDeletionPlan(id: site.id).canTrashFolder)
        }
    }

    func testForeignPendingDumpIsUntouched() throws {
        try withFixture { stack, settings in
            let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
            try encode([site], to: settings.sites)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            for (owner, schema) in [("other", "lw_demo"), ("demo", "lw_other")] {
                let pending = Generation(site: owner, database: schema, id: UUID().uuidString.lowercased(), parent: nil,
                                         sha256: "", size: 0, createdAt: Date(), host: "", product: "", version: "",
                                         appVersion: "", complete: true)
                try store.write(GenerationState(pending: pending))
                try save("pending", to: store.staged(pending.id))
                XCTAssertThrowsError(try stack.deleteSite(id: site.id)) { XCTAssertTrue($0.localizedDescription.contains("保留中")) }
                XCTAssertEqual(try String(contentsOf: store.staged(pending.id), encoding: .utf8), "pending")
                XCTAssertEqual(try stack.readSites(settings), [site])
            }
        }
    }

    func testDeletionRequiresConfirmedRegistrationAndFolderIncludingLegacySites() throws {
        try withFixture { stack, settings in
            let site = Site(id: "demo", name: "Original", path: "demo", kind: .staticSite, database: nil,
                            php: nil, createdFolder: true)
            try encode([site], to: settings.sites)
            let folder = settings.htdocs.appending(path: site.path)
            try directory(folder)
            let plan = try stack.siteDeletionPlan(id: site.id, deleteFolder: true)
            func requireReconfirmation() {
                XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true, confirmedPlan: plan) { _ in
                    XCTFail("確認後に変わった対象を削除してはいけません")
                    return nil
                }) { XCTAssertTrue($0.localizedDescription.contains("開き直し")) }
                XCTAssertFalse(entryIsMissing(folder))
            }
            let renamed = Site(id: site.id, name: "Changed", path: site.path, kind: site.kind,
                               database: nil, php: nil, createdFolder: true)
            try encode([renamed], to: settings.sites)
            requireReconfirmation()
            XCTAssertEqual(try stack.readSites(settings), [renamed])
            try encode([site], to: settings.sites)
            try fs.moveItem(at: folder, to: settings.htdocs.appending(path: "previous"))
            try directory(folder)
            requireReconfirmation()
            XCTAssertEqual(try stack.readSites(settings), [site])
        }
    }

    func testDeletionRollbackMergesSyncedRowsAndReportsSameIDConflict() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .staticSite)
            let original = try XCTUnwrap(stack.readSites(settings).first)
            var originalRows = try registrations(settings)
            originalRows[0]["future"] = ["preserved through removal", "and restoration"]
            try writeRegistrations(originalRows, settings)
            let other = Site(id: "other", name: "Synced", path: "other", kind: .staticSite, database: nil, php: nil)
            let replacement = Site(id: "demo", name: "Recreated", path: "new", kind: .staticSite, database: nil, php: nil)
            for concurrent in [[other], [replacement, other]] {
                XCTAssertThrowsError(try stack.deleteSite(id: "demo", deleteFolder: true) { _ in
                    try encode(concurrent, to: settings.sites)
                    var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings.sites))
                        as? [[String: Any]])
                    rows[rows.count - 1]["syncedField"] = "keep"
                    try JSONSerialization.data(withJSONObject: rows).write(to: settings.sites)
                    throw LocalWebError("ゴミ箱の試験エラー")
                }) { error in
                    XCTAssertEqual(error.localizedDescription.contains("同じ ID の登録と競合"), concurrent.contains(replacement))
                    if concurrent.contains(replacement) {
                        XCTAssertTrue(error.localizedDescription.contains(stack.layout.backups.path + "/deleted-registration-"))
                    }
                }
                XCTAssertEqual(try stack.readSites(settings), concurrent.contains(replacement) ? concurrent : [original, other])
                let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings.sites))
                    as? [[String: Any]])
                XCTAssertEqual(rows.last?["syncedField"] as? String, "keep")
                if !concurrent.contains(replacement) {
                    XCTAssertEqual(rows[0] as NSDictionary, originalRows[0] as NSDictionary)
                }
            }
            let recovery = try XCTUnwrap(fs.contentsOfDirectory(at: stack.layout.backups, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("deleted-registration-") })
            XCTAssertEqual(try decode(Site.self, from: recovery.appending(path: "deleted-registration.json")), original)
            let recovered = try JSONSerialization.jsonObject(with: Data(contentsOf: recovery.appending(path: "deleted-registration.json")))
            XCTAssertEqual(recovered as? NSDictionary, originalRows[0] as NSDictionary)
            XCTAssertThrowsError(try stack.resumeDeletion(id: original.id))
            let plan = try stack.resumeDeletionPlan(id: original.id)
            try stack.discardDeletionRecord(id: original.id, planToken: XCTUnwrap(plan.token))
            XCTAssertEqual(try decode(Site.self, from: recovery.appending(path: "deleted-registration.json")), original)
        }
    }

    #if DEBUG
    func testRollbackPreservesUpdateArrivingAfterReadingRegistry() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .staticSite)
            let original = try XCTUnwrap(stack.readSites(settings).first)
            let other = Site(id: "other", name: "Synced", path: "other", kind: .staticSite, database: nil, php: nil)
            try encode([original, other], to: settings.sites)
            var interrupted = stack
            interrupted.deletionCheckpoint = { point in
                guard point == "before-rollback-write" else { return }
                // Only an unknown field changes, so comparing decoded Site arrays would miss this update.
                var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings.sites))
                    as? [[String: Any]])
                XCTAssertEqual(rows.count, 1)
                rows[0]["syncedField"] = "arrived after rollback read"
                let bytes = try JSONSerialization.data(withJSONObject: rows)
                try bytes.write(to: settings.sites, options: .atomic)
            }
            XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true) { _ in
                throw LocalWebError("ゴミ箱の試験エラー。")
            }) { error in
                XCTAssertTrue(error.localizedDescription.hasPrefix("ゴミ箱の試験エラー。復元未完了"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("再読後"))
            }
            XCTAssertEqual(try registrations(settings).first?["syncedField"] as? String, "arrived after rollback read")
            let recovery = try XCTUnwrap(fs.contentsOfDirectory(at: stack.layout.backups, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("deleted-registration-") })
            XCTAssertEqual(try decode(Site.self, from: recovery.appending(path: "deleted-registration.json")), original)
        }
    }
    #endif

    func testInterruptedDeletionKeepsPendingStateAndDumpAvailableForRetry() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            let id = UUID().uuidString.lowercased()
            let dump = store.staged(id)
            try save("unpublished fixture", to: dump)
            let digest = try fileDigest(dump)
            let pending = Generation(site: site.id, database: "lw_demo", id: id, parent: nil, sha256: digest.sha256,
                                     size: digest.size, createdAt: Date(), host: "", product: "", version: "",
                                     appVersion: "", complete: true)
            try store.write(GenerationState(unsaved: true, pending: pending))
            let ready = stack.layout.root.appending(path: "backup-ready")
            try executable(settings.maria.appending(path: "bin/mariadb-dump"), """
                [ -f "$HOME/state/demo.json" ] && [ -f "$HOME/dumps-staging/\(id).sql.gz" ] || exit 1
                touch "$HOME/backup-saw-pending"
                [ -f "$HOME/backup-ready" ] || exit 1
                echo '-- Dump completed'
                """)
            XCTAssertThrowsError(try stack.deleteSite(id: site.id))
            XCTAssertFalse(entryIsMissing(stack.layout.root.appending(path: "backup-saw-pending")))
            XCTAssertEqual(try store.pendingDumpForDeletion(), dump)
            try save("", to: ready)
            XCTAssertThrowsError(try stack.deleteSite(id: site.id, deleteFolder: true) { _ in
                XCTAssertEqual(try store.state().pending?.id, id)
                XCTAssertEqual(try String(contentsOf: dump, encoding: .utf8), "unpublished fixture")
                throw LocalWebError("ゴミ箱の試験エラー")
            }) { XCTAssertTrue($0.localizedDescription.contains("ゴミ箱の試験エラー")) }
            try stack.deleteSite(id: site.id)
            XCTAssertTrue(entryIsMissing(dump))
            XCTAssertTrue(entryIsMissing(store.stateFile))
        }
    }

    func testDeletionVerifiesPendingFileAndOtherLocalStateBeforeMovingIt() throws {
        try withFixture { stack, settings in
            let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
            try encode([site], to: settings.sites)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            let uuid = UUID().uuidString.lowercased()
            let dump = store.staged(uuid)
            func state(_ metadata: [String: Any] = [:]) throws {
                let fields: [String: Any] = ["site": site.id, "database": "lw_demo", "id": uuid]
                let data = try JSONSerialization.data(withJSONObject: ["pending": fields.merging(metadata) { _, rhs in rhs }])
                try data.write(to: store.stateFile)
            }
            func refused(_ diagnostic: String) throws {
                XCTAssertThrowsError(try stack.deleteSite(id: site.id)) {
                    XCTAssertTrue($0.localizedDescription.contains(diagnostic), $0.localizedDescription)
                }
                XCTAssertEqual(try stack.readSites(settings), [site])
                XCTAssertFalse(entryIsMissing(store.stateFile))
            }
            try state()
            try refused("形式")
            try directory(dump)
            try refused("形式")
            try removeEmptyDirectory(dump)
            let original = stack.layout.backups.appending(path: "original")
            try save("fixture", to: original)
            try fs.createSymbolicLink(at: dump, withDestinationURL: original)
            try refused("形式")
            try fs.removeItem(at: dump)
            try fs.copyItem(at: original, to: dump)
            let digest = try fileDigest(original)
            try state(["size": digest.size + 1])
            try refused("サイズ")
            try state(["sha256": String(repeating: "0", count: 64)])
            try refused("SHA-256")
            try state(["size": digest.size, "sha256": digest.sha256])
            let orphan = stack.layout.state.appending(path: "other.json")
            try encode(["pending": ["site": "other", "database": "lw_other", "id": uuid.uppercased()]], to: orphan)
            try refused("他サイト")
            XCTAssertEqual(try Data(contentsOf: dump), try Data(contentsOf: original))
            try removeIfPresent(orphan)
            XCTAssertEqual(try store.pendingDumpForDeletion(), dump)
            try state(["sha256": digest.sha256])
            XCTAssertEqual(try store.pendingDumpForDeletion(), dump)
            try state(["size": digest.size])
            XCTAssertEqual(try store.pendingDumpForDeletion(), dump)
            try state()
            try refused("作成 ID")
            // Keep testing digest-less pending files after ownership is independently proven.
            var owned = site
            owned.creationId = UUID()
            try encode([owned], to: settings.sites)
            let owner = try XCTUnwrap(owned.creationId).uuidString
            let metadata: [String: Any] = ["creationId": owner, "pending":
                ["site": site.id, "database": "lw_demo", "id": uuid, "creationId": owner]]
            try JSONSerialization.data(withJSONObject: metadata).write(to: store.stateFile)
            try stack.deleteSite(id: site.id)
            XCTAssertTrue(entryIsMissing(dump))
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
        }
    }

    func testAccountDeletionFailureRestoresDumpOrReportsManualRecovery() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            try save("", to: stack.layout.root.appending(path: "fail-drop-user"))
            for failRestore in [false, true] {
                if failRestore { try save("", to: stack.layout.root.appending(path: "fail-restore")) }
                XCTAssertThrowsError(try stack.deleteSite(id: "demo")) {
                    let message = $0.localizedDescription
                    XCTAssertTrue(message.contains("アカウント削除未確認"), message)
                    if failRestore {
                        for word in ["未完了", "DB の復元", "backups/deleted-", "run/mariadb.sock", "SQL ダンプ"] {
                            XCTAssertTrue(message.contains(word), message)
                        }
                    } else { XCTAssertTrue(message.contains("復元しました"), message) }
                }
                XCTAssertEqual(entryIsMissing(stack.layout.data.appending(path: "lw_demo")), failRestore)
                XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
                XCTAssertEqual(try stack.readSites(settings), [site])
                XCTAssertNotNil(try stack.siteDatabaseConnection(id: site.id))
            }
        }
    }

    func testLostDropUserReplyRestoresAccountAndDatabase() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            try save("", to: stack.layout.root.appending(path: "lost-drop-reply"))
            XCTAssertThrowsError(try stack.deleteSite(id: "demo")) {
                XCTAssertTrue($0.localizedDescription.contains("復元しました"), $0.localizedDescription)
            }
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
            XCTAssertEqual(try stack.readSites(settings).map(\.id), ["demo"])
        }
    }

    func testHtdocsDeletionReturnsRestartNotice() throws {
        try withFixture { stack, _ in
            try stack.createSite(id: "demo", kind: .php, database: true)
            try encode(ServiceRecord(process: identity(getpid()), transition: nil, error: nil),
                       to: stack.layout.record("apache"))
            try encode(PublishedSites(sites: [], mode: .apache), to: stack.publicationFile)
            XCTAssertTrue(try XCTUnwrap(stack.deleteSite(id: "demo")).contains("htdocs モードを停止"))
        }
    }

    #if DEBUG
    func testMAMPPreflightDetectsVersionAndDumpReusesIt() throws {
        try withFixture { stack, settings in
            let root = settings.sharedRoot.deletingLastPathComponent()
            let source = root.appending(path: "source")
            try directory(source)
            try save(MAMPSiteImportTests.standardConfig(), to: source.appending(path: "wp-config.php"))
            let mamp = MAMPInstallation(root: root.appending(path: "MAMP"), series: "80")
            try directory(mamp.data)
            let probes = root.appending(path: "probes")
            let probe = """
                test "$#" = 2 && test "$1" = '--no-defaults' && test "$2" = '--version' || exit 3
                echo probe >> '\(probes.path)'
                """
            try executable(mamp.server, probe + "\necho 'mysql  Ver 9.1.1'")
            var stages: [MAMPSiteImportStage] = []
            func run() throws -> MAMPSiteImportResult {
                stages = []
                return try stack.importMAMPSite(folder: source, id: "demo", path: nil, name: nil, php: "8.3",
                                                installation: { mamp }, progress: { stages.append($0) })
            }
            XCTAssertThrowsError(try run()) { error in
                let failure = error as? MAMPImportFailure
                XCTAssertEqual(failure?.kind, .versionUnavailable)
                XCTAssertNil(failure?.version)
                XCTAssertTrue(failure?.body.contains(coreText("mampMigration.failure.versionUnavailable")) == true)
            }
            XCTAssertEqual(stages, [.preflight])
            XCTAssertEqual(try String(contentsOf: probes, encoding: .utf8), "probe\n")

            try executable(mamp.server, probe + "\necho 'mysqld  Ver 9.1.1'")
            XCTAssertThrowsError(try run()) { error in
                let failure = error as? MAMPImportFailure
                XCTAssertEqual(failure?.kind, .compatibility)
                XCTAssertEqual(failure?.version, "9.1.1")
                XCTAssertTrue(failure?.body.contains(coreText("mampMigration.failure.version", "9.1.1")) == true)
            }
            XCTAssertEqual(stages, [.preflight, .dump])
            XCTAssertEqual(try String(contentsOf: probes, encoding: .utf8), "probe\nprobe\n")
            XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: "migration")))
        }
    }

    func testMAMPPreflightRejectsRegisteredIDAndNonemptyDestination() throws {
        try withFixture { stack, settings in
            let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
            try directory(source)
            try save(MAMPSiteImportTests.standardConfig(), to: source.appending(path: "wp-config.php"))
            let operations = MAMPSiteImportOperations(
                requireStopped: { XCTFail("事前確認で停止する必要があります") },
                dump: { _, _ in throw LocalWebError("unexpected dump") },
                compare: { _ in XCTFail("unexpected compare") },
                importDB: { _, _, _ in XCTFail("unexpected import") },
                start: { _ in XCTFail("unexpected start") }
            )
            let contained = settings.htdocs.appending(path: "inside")
            try directory(contained)
            try save(MAMPSiteImportTests.standardConfig(), to: contained.appending(path: "wp-config.php"))
            for path in ["inside", "inside/child", "sibling"] {
                XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: contained, id: "demo", path: path, name: nil,
                                                               php: "8.3", operations: operations)) {
                    XCTAssertTrue($0.localizedDescription.contains("重なっています"), $0.localizedDescription)
                }
            }
            XCTAssertTrue(mampFoldersOverlap(settings.sharedRoot, contained))
            XCTAssertFalse(mampFoldersOverlap(source, contained))
            try stack.createSite(id: "demo", path: "registered", kind: .staticSite)
            XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: "other", name: nil,
                                                          php: "8.3", operations: operations)) { error in
                XCTAssertTrue(error.localizedDescription.contains("重複"))
            }

            let destination = settings.htdocs.appending(path: "destination")
            try directory(destination)
            let content = destination.appending(path: ".htaccess")
            try save("existing fixture", to: content)
            XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "other", path: "destination", name: nil,
                                                          php: "8.3", operations: operations)) { error in
                XCTAssertTrue(error.localizedDescription.contains("空ではありません"))
            }
            XCTAssertEqual(try String(contentsOf: content, encoding: .utf8), "existing fixture")
        }
    }

    func testMAMPRejectsDropInsAndUnresolvedConfigurationBeforeImport() throws {
        try withFixture { stack, settings in
            let root = settings.sharedRoot.deletingLastPathComponent()
            let sharedBefore = try fs.contentsOfDirectory(atPath: settings.sharedRoot.path).sorted()
            let registryBefore = try Data(contentsOf: settings.sites)
            let operations = MAMPSiteImportOperations(
                requireStopped: { XCTFail("unexpected MAMP operation") },
                dump: { _, _ in throw LocalWebError("unexpected dump") },
                compare: { _ in XCTFail("unexpected compare") },
                importDB: { _, _, _ in XCTFail("unexpected import") },
                start: { _ in XCTFail("unexpected start") })
            let cases = [
                ("absolute-alias", "define('WP_CONTENT_DIR', '\(settings.htdocs.appending(path: "DEMO/Content").path)');", "Content/db.php",
                 "サイトフォルダ外"),
                ("standard", "", "wp-content/db.php", "wp-content/db.php"),
                ("custom", "define('WP_CONTENT_DIR', __DIR__ . '/content');", "content/db.php", "content/db.php"),
                ("included", "require_once __DIR__ . '/content-settings.php';", "content/db.php", "content/db.php"),
                ("dynamic", "define('WP_CONTENT_DIR', getenv('CONTENT'));", nil, "実効位置を静的に確定できません"),
                ("unknown-include", "require CONFIG_PATH;", nil, "読み込む設定ファイルのパスを解決できません"),
                ("conditional", "if (!defined('WP_CONTENT_DIR')) { define('WP_CONTENT_DIR', __DIR__ . '/alt'); }",
                 nil, "条件付き設定を解釈できません"),
                ("conditional-root", "if (!defined('ABSPATH')) { define('ABSPATH', __DIR__ . '/alt/'); }",
                 nil, "条件付き設定を解釈できません"),
                ("conditional-core", "if (!defined('WPINC')) { define('WPINC', 'alt-includes'); }",
                 nil, "条件付き設定を解釈できません"),
                ("duplicate", "define('WP_CONTENT_DIR', __DIR__ . '/one'); define('WP_CONTENT_DIR', __DIR__ . '/two');",
                 nil, "WP_CONTENT_DIR に複数の定義または解決できない式があります"),
            ]
            for (name, extra, relativeDropIn, reason) in cases {
                if name == "absolute-alias", try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true { continue }
                let source = root.appending(path: name)
                try directory(source)
                let config = source.appending(path: "wp-config.php")
                let original = MAMPSiteImportTests.standardConfig(extra: extra)
                try save(original, to: config)
                if name == "included" {
                    try save("<?php\ndefine('WP_CONTENT_DIR', dirname(__FILE__) . '/content');",
                             to: source.appending(path: "content-settings.php"))
                }
                if let relativeDropIn {
                    let dropIn = source.appending(path: relativeDropIn)
                    try directory(dropIn.deletingLastPathComponent())
                    try save("fixture", to: dropIn)
                }
                var stages: [MAMPSiteImportStage] = []
                XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil, name: nil,
                                                              php: "8.3", progress: { stages.append($0) },
                                                              operations: operations)) { error in
                    XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
                }
                XCTAssertEqual(stages, [.preflight])
                XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
                if let relativeDropIn {
                    XCTAssertEqual(try String(contentsOf: source.appending(path: relativeDropIn), encoding: .utf8), "fixture")
                }
                XCTAssertEqual(try Data(contentsOf: settings.sites), registryBefore)
                XCTAssertEqual(try fs.contentsOfDirectory(atPath: settings.sharedRoot.path).sorted(), sharedBefore)
                XCTAssertTrue(try fs.contentsOfDirectory(atPath: settings.htdocs.path).isEmpty)
            }
        }
    }

    func testMAMPChecksCopyBeforeSharedPlacement() throws {
        try withFixture { stack, settings in
            let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
            try directory(source.appending(path: "wp-content"))
            try save(MAMPSiteImportTests.standardConfig(), to: source.appending(path: "wp-config.php"))
            let dropIn = source.appending(path: "wp-content/db.php")
            let job = stack.layout.root.appending(path: "migration/mamp-test")
            try directory(job)
            let registryBefore = try Data(contentsOf: settings.sites)
            let sharedBefore = try fs.contentsOfDirectory(atPath: settings.sharedRoot.path).sorted()
            let operations = MAMPSiteImportOperations(
                requireStopped: {},
                dump: { _, record in record(job); return job },
                compare: { _ in try save("arrived during copy", to: dropIn) },
                importDB: { _, _, _ in XCTFail("unexpected import") },
                start: { _ in XCTFail("unexpected start") })
            var stages: [MAMPSiteImportStage] = []
            XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil, name: nil,
                                                          php: "8.3", progress: { stages.append($0) },
                                                          operations: operations)) { error in
                XCTAssertTrue(error.localizedDescription.contains(stack.layout.staging.path), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("wp-content/db.php"))
            }
            XCTAssertEqual(stages, [.preflight, .dump, .compare, .copy, .cleanup])
            XCTAssertEqual(try Data(contentsOf: settings.sites), registryBefore)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: settings.sharedRoot.path).sorted(), sharedBefore)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: settings.htdocs.path).isEmpty)
            XCTAssertEqual(try String(contentsOf: dropIn, encoding: .utf8), "arrived during copy")
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty)
        }
    }

    func testMAMPWithoutDropInCompletesImport() throws {
        try withFixture { stack, settings in
            let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
            try directory(source)
            let original = MAMPSiteImportTests.standardConfig(extra: "// define('WP_CONTENT_DIR', dynamic());")
            try save(original, to: source.appending(path: "wp-config.php"))
            try directory(source.appending(path: "content-target"))
            try fs.createSymbolicLink(atPath: source.appending(path: "wp-content").path, withDestinationPath: "content-target")
            let job = stack.layout.root.appending(path: "migration/mamp-test")
            try directory(job)
            try executable(settings.brewPrefix.appending(path: "bin/wp"), #"""
                if [ "$5" = search-replace ]; then
                    for argument in "$@"; do
                        case "$argument" in
                            *'before_invoke:search-replace'*) guarded=yes ;;
                            --dry-run) dry=yes ;;
                        esac
                    done
                    [ "$guarded" = yes ] || exit 2
                    if [ "$dry" = yes ]; then
                        touch "$HOME/dry-run"
                    else
                        [ -f "$HOME/dry-run" ] || exit 2
                        touch "$HOME/replaced"
                    fi
                    printf '\nlocalredmine-db-verified\n2\n'
                    exit 0
                fi
                case "$5 $6" in
                  'eval ;') printf '\nlocalredmine-db-verified\n' ;;
                  'option get') printf 'http://localhost:28080/demo\n' ;;
                  'post list') printf '[]\n' ;;
                  *) exit 1 ;;
                esac
                """#)
            var operations = MAMPSiteImportOperations(
                requireStopped: {},
                dump: { _, record in record(job); return job },
                compare: { _ in },
                importDB: { _, _, _ in },
                start: { _ in })
            operations.request = { url in
                XCTAssertEqual(url.absoluteString, "http://localhost:28080/demo/")
                return CommandResult(code: 0, text: "200")
            }
            // The fixture emulates readiness and an unused schema before reading WordPress options.
            try executable(settings.client, #"""
                sql="$(cat)"
                case "$sql" in
                  'SELECT @@datadir;') echo "$HOME/mariadb/" ;;
                  'SELECT 1;') printf '1\n' ;;
                  "CREATE USER IF NOT EXISTS 'lw_admin'"*) exit 0 ;;
                  *'SELECT (SELECT COUNT(*)'*) printf '0\n' ;;
                  'SELECT option_value '*)
                    if [ -f "$HOME/replaced" ]; then
                      printf 'http://localhost:28080/demo\n'
                    else
                      printf 'http://localhost:8888/old\n'
                    fi ;;
                  *) exit 1 ;;
                esac
                """#)
            let result = try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil, name: nil,
                                                 php: "8.3", operations: operations)
            XCTAssertEqual(result.url.absoluteString, "http://localhost:28080/demo")
            XCTAssertEqual(try stack.readSites(settings).map(\.id), ["demo"])
            XCTAssertFalse(entryIsMissing(stack.layout.root.appending(path: "replaced")))
            XCTAssertFalse(entryIsMissing(settings.htdocs.appending(path: "demo/wp-config.php")))
            XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: settings.htdocs.appending(path: "demo/wp-content").path),
                           "content-target")
            XCTAssertEqual(try String(contentsOf: source.appending(path: "wp-config.php"), encoding: .utf8), original)
        }
    }

    func testMAMPRejectsOutsideContentBeforeDump() throws {
        try withFixture { stack, settings in
            let root = settings.sharedRoot.deletingLastPathComponent()
            let outside = root.appending(path: "outside")
            try directory(outside)
            let operations = MAMPSiteImportOperations(
                requireStopped: { XCTFail("unexpected MAMP operation") },
                dump: { _, _ in throw LocalWebError("unexpected dump") },
                compare: { _ in XCTFail("unexpected compare") }, importDB: { _, _, _ in XCTFail("unexpected import") },
                start: { _ in XCTFail("unexpected start") })
            for (index, target) in [outside, root.appending(path: "missing"), outside, root.appending(path: "dangling")].enumerated() {
                let source = root.appending(path: "source-\(index)")
                try directory(source)
                let content = source.appending(path: "wp-content")
                if index >= 2 { try fs.createSymbolicLink(at: content, withDestinationURL: target) }
                let extra = index >= 2 ? "" : "define('WP_CONTENT_DIR', '\(target.path)');"
                try save(MAMPSiteImportTests.standardConfig(extra: extra), to: source.appending(path: "wp-config.php"))
                XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil,
                                                                         name: nil, php: "8.3", operations: operations)) {
                    XCTAssertTrue($0.localizedDescription.contains("WP_CONTENT_DIR"), $0.localizedDescription)
                    XCTAssertTrue($0.localizedDescription.contains(target.path), $0.localizedDescription)
                    XCTAssertTrue($0.localizedDescription.contains(source.path), $0.localizedDescription)
                }
            }
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
        }
    }

    func testMAMPBlocksWritesWhenLiveDatabaseTargetDiffersOrCannotBeRead() throws {
        for (unavailable, language) in [(false, "ja"), (true, "ja"), (false, "en"), (true, "en")] {
            try withFixture { stack, settings in
                let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
                try directory(source)
                let original = MAMPSiteImportTests.standardConfig()
                let config = source.appending(path: "wp-config.php")
                try save(original, to: config)
                try save("RewriteEngine On\nRewriteBase /old/\n", to: source.appending(path: ".htaccess"))
                let job = stack.layout.root.appending(path: "migration/mamp-test")
                try directory(job)
                let probe = unavailable ? "null" : #"""
                    {"database":"mamp_blog","prefix":"custom_","socket":"/different.sock","datadir":"/other/data","transport":"UNIX socket","configuredName":"mamp_blog","configuredHost":"localhost:/different.sock"}
                    """#
                try executable(settings.brewPrefix.appending(path: "bin/wp"), """
                    [ "$5 $6" = 'eval ;' ] || { touch "$HOME/unexpected-wp-command"; exit 2; }
                    case "$7" in *'SELECT DATABASE(), @@socket, @@datadir'*) ;; *) exit 2 ;; esac
                    printf '%s\\n' 'localredmine-db-target:\(probe)'
                    printf '%s\\n' 'db;fixture' >&2
                    exit 1
                    """)
                let db = Database(settings: settings, layout: stack.layout)
                let operations = MAMPSiteImportOperations(
                    requireStopped: {},
                    dump: { _, record in record(job); return job }, compare: { _ in },
                    importDB: { site, _, _ in
                        try db.prepare([site])
                        try GenerationStore(site: site, settings: settings, layout: stack.layout).write(GenerationState(unsaved: true))
                    },
                    start: { _ in XCTFail("the site cannot be published before verification") })
                try Localization.$languageOverride.withValue(language) {
                    XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil,
                                                                           name: nil, php: "8.3", operations: operations)) {
                        let message = $0.localizedDescription
                        XCTAssertTrue(message.contains("DB_HOST"), message)
                        XCTAssertTrue(message.contains("custom_"), message)
                        XCTAssertTrue(message.contains(stack.layout.socket("mariadb").path), message)
                        XCTAssertEqual(message.contains("/different.sock"), !unavailable, message)
                        XCTAssertFalse(message.contains("db;fixture"), message)
                    }
                }
                XCTAssertFalse(entryIsMissing(job.appending(path: "incomplete-site")))
                XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: "unexpected-wp-command")))
                XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: "demo")))
                XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "mamp_blog")))
                XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "mamp_blog-user")))
                XCTAssertTrue(try stack.readSites(settings).isEmpty)
                XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), original)
                XCTAssertEqual(try String(contentsOf: job.appending(path: "incomplete-site/.htaccess"), encoding: .utf8),
                               "RewriteEngine On\nRewriteBase /old/\n")
            }
        }
    }

    func testMAMPReplacementBeforeImportPreservesFolderAndSkipsDatabase() throws {
        try withFixture { stack, settings in
            let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
            try directory(source)
            try save(MAMPSiteImportTests.standardConfig(), to: source.appending(path: "wp-config.php"))
            let job = stack.layout.root.appending(path: "migration/mamp-test")
            try directory(job)
            let operations = MAMPSiteImportOperations(requireStopped: {}, dump: { _, record in record(job); return job },
                compare: { _ in }, importDB: { _, _, _ in XCTFail("replacement imported"); throw CreationMismatch() },
                start: { _ in XCTFail("replacement started") })
            XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: nil, name: nil, php: "8.3",
                progress: { stage in
                    if stage == .database {
                        var rows = try! self.registrations(settings)
                        rows[0]["creationId"] = UUID().uuidString
                        try! self.writeRegistrations(rows, settings)
                    }
                }, operations: operations))
            XCTAssertFalse(entryIsMissing(settings.htdocs.appending(path: "demo/wp-config.php")))
            XCTAssertEqual(try stack.readSites(settings).count, 1)
        }
    }

    func testMAMPFailureRemovesImportArtifactsAndRestoresEmptyFolder() throws {
        try withFixture { stack, settings in
            let source = settings.sharedRoot.deletingLastPathComponent().appending(path: "source")
            let uploads = source.appending(path: "wp-content/uploads")
            try directory(uploads)
            try save("media fixture", to: uploads.appending(path: "media"))
            let config = source.appending(path: "wp-config.php")
            try save(MAMPSiteImportTests.standardConfig(), to: config)
            let rules = source.appending(path: ".htaccess")
            let history = source.appending(path: ".git/history")
            try directory(history)
            try save("synthetic old config", to: history.appending(path: "wp-config.php"))
            try save("synthetic swap", to: source.appending(path: ".wp-config.php.swo"))
            try save("rules fixture", to: rules)
            try fs.setAttributes([.posixPermissions: 0o640], ofItemAtPath: rules.path)

            let empty = settings.htdocs.appending(path: "existing")
            try directory(empty)
            let originalInode = try stack.inode(empty)
            let migration = stack.layout.root.appending(path: "migration/mamp-test")
            try directory(migration)
            let dump = migration.appending(path: "dump-fixture.sql")
            try save("dump fixture", to: dump)
            try stack.addSite(id: "other", path: "other", kind: .staticSite, php: nil, database: false)
            var initial = try registrations(settings)
            initial[0]["future"] = "preserved during import"
            try writeRegistrations(initial, settings)
            var stages: [MAMPSiteImportStage] = []
            let db = Database(settings: settings, layout: stack.layout)
            let operations = MAMPSiteImportOperations(
                requireStopped: {},
                dump: { schema, record in
                    XCTAssertEqual(schema.site.database, "mamp_blog")
                    record(migration)
                    return migration
                },
                compare: {
                    XCTAssertEqual($0, migration)
                    var rows = try self.registrations(settings)
                    rows[0]["name"] = "Updated before registration"
                    try self.writeRegistrations(rows, settings)
                },
                importDB: { expected, job, previousData in
                    let id = expected.id
                    XCTAssertEqual(job, migration)
                    let site = try XCTUnwrap(stack.readSites(settings).first { $0.id == id })
                    let retained = try XCTUnwrap(self.registrations(settings).first)
                    XCTAssertEqual(retained["name"] as? String, "Updated before registration")
                    XCTAssertEqual(retained["future"] as? String, "preserved during import")
                    XCTAssertEqual(site.id, id)
                    XCTAssertEqual(site.kind, .wordpress)
                    XCTAssertNil(site.createdFolder)
                    XCTAssertFalse(site.ownsFolder(empty))
                    let target = settings.htdocs.appending(path: site.path)
                    let copiedConfig = try String(contentsOf: target.appending(path: "wp-config.php"), encoding: .utf8)
                    XCTAssertTrue(copiedConfig.contains("getenv('LOCALREDMINE_SITE_CONFIG')"))
                    let copiedRules = target.appending(path: ".htaccess")
                    XCTAssertEqual(try fs.attributesOfItem(atPath: copiedRules.path)[.posixPermissions] as? Int, 0o640)
                    XCTAssertEqual(try String(contentsOf: target.appending(path: "wp-content/uploads/media"),
                                              encoding: .utf8), "media fixture")
                    let original = try XCTUnwrap(fs.contentsOfDirectory(at: stack.layout.backups,
                                                                         includingPropertiesForKeys: nil).first)
                    XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: config))
                    try directory(previousData)
                    try db.prepare([site])
                    try GenerationStore(site: site, settings: settings, layout: stack.layout).write(
                        GenerationState(unsaved: true))
                },
                start: { _ in
                    var rows = try self.registrations(settings)
                    rows[0]["name"] = "Updated during rollback"
                    rows[0]["future"] = "new field value"
                    rows.append(["id": "new", "path": "new", "name": "Added", "kind": "static", "future": ["new"]])
                    try self.writeRegistrations(rows, settings)
                    try save("added during import", to: empty.appending(path: "user-file"))
                    throw LocalWebError("起動の試験エラー")
                },
                verifyDatabase: { _, _ in }
            )
            func observe(_ stage: MAMPSiteImportStage) {
                stages.append(stage)
                if stage == .configure {
                    XCTAssertEqual(try decode([String].self, from: migration.appending(path: "excluded-configs.json")),
                                   [".git", ".wp-config.php.swo"])
                    XCTAssertFalse(entryIsMissing(migration.appending(path: "excluded-configs/.git/history/wp-config.php")))
                    XCTAssertTrue(try fs.contentsOfDirectory(atPath: settings.sharedRoot.path)
                        .filter { $0.hasPrefix(".mamp-site-") }.isEmpty)
                }
            }
            try Localization.$languageOverride.withValue("en") {
                XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: source, id: "demo", path: "existing", name: nil,
                                                              php: "8.3", progress: observe,
                                                              operations: operations)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("Failed step: Starting the site"))
                    XCTAssertTrue(error.localizedDescription.contains("起動の試験エラー"))
                    XCTAssertTrue(error.localizedDescription.contains(migration.path))
                    XCTAssertFalse(error.localizedDescription.contains("Cleanup failed"))
                }
            }
            XCTAssertEqual(stages, [.preflight, .dump, .compare, .copy, .configure, .register, .database, .start, .cleanup])
            let remaining = try registrations(settings)
            XCTAssertEqual(remaining.compactMap { $0["id"] as? String }, ["other", "new"])
            XCTAssertEqual(remaining[0]["name"] as? String, "Updated during rollback")
            XCTAssertEqual(remaining[0]["future"] as? String, "new field value")
            XCTAssertEqual(remaining[1]["future"] as? [String], ["new"])
            XCTAssertEqual(try String(contentsOf: empty.appending(path: "user-file"), encoding: .utf8),
                           "added during import")
            XCTAssertEqual(try stack.inode(empty), originalInode)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: empty.path), ["user-file"])
            XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "mamp_blog")))
            XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "mamp_blog-user")))
            XCTAssertTrue(entryIsMissing(siteConfig("demo", layout: stack.layout)))
            XCTAssertTrue(entryIsMissing(stack.layout.state.appending(path: "demo.json")))
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.backups.path).isEmpty)
            XCTAssertTrue(entryIsMissing(stack.publicationFile))
            XCTAssertNil(try decode(Accounts.self, from: stack.layout.account).sites["demo"])
            XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), MAMPSiteImportTests.standardConfig())
            XCTAssertEqual(try String(contentsOf: dump, encoding: .utf8), "dump fixture")
            XCTAssertEqual(try String(contentsOf: migration.appending(path: "site-import-error.txt"), encoding: .utf8),
                           "Failed stage: Starting the site\n")
        }
    }
    #endif

    #if DEBUG
    func testLegacyDeletionJournalPrecedesIdentityAssignmentAndAdoptsWinner() throws {
        for point in ["before-identify", "after-identify"] {
            try withFixture { stack, settings in
                let row: [String: Any] = ["id": "demo", "name": "legacy", "path": "demo",
                                          "kind": "static", "unknown": [1, 2]]
                try writeRegistrations([row], settings)
                let original = try SiteRegistry(settings).registration(at: 0)
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: "demo"))
                let recorded = try XCTUnwrap(stack.deletionRecords().first)
                XCTAssertEqual(recorded.originalRegistration, original)
                if point == "before-identify" {
                    XCTAssertEqual(try SiteRegistry(settings).registration(at: 0), original)
                    try SiteRegistry.apply(.identify(UUID(), matching: original), id: "demo", in: settings)
                }
                let winner = try XCTUnwrap(stack.readSites(settings).first?.creationId)
                interrupted.deletionCheckpoint = { if $0 == "before-registration" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.resumeDeletion(id: "demo"))
                XCTAssertEqual(try stack.deletionRecords().first?.creationId, winner)
                try stack.resumeDeletion(id: "demo")
                XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
                XCTAssertTrue(try stack.readSites(settings).isEmpty)
            }
        }
    }

    func testEveryDeletionBoundaryResumesEvenWhenReplayIsInterrupted() throws {
        for step in DeletionStep.allCases where step != .registrationRemoving {
            for edge in ["before", "after"] {
                let point = "\(edge)-\(step.rawValue)"
                try withFixture { stack, settings in
                    try stack.createSite(id: "demo", kind: .php, database: true)
                    try stack.createSite(id: "other", kind: .php, database: true)
                    let site = try XCTUnwrap(stack.readSites(settings).first)
                    let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
                    try directory(store.folder)
                    try save("history", to: store.folder.appending(path: "fixture"))
                    let pendingID = UUID().uuidString.lowercased()
                    let pending = store.staged(pendingID)
                    try save("pending", to: pending)
                    let digest = try fileDigest(pending)
                    let draft = Generation(site: site.id, database: "lw_demo", id: pendingID, parent: nil,
                                           sha256: digest.sha256, size: digest.size, createdAt: Date(), host: "test",
                                           product: "MariaDB", version: "11.8", appVersion: "0.7.1", complete: true)
                    try store.write(GenerationState(unsaved: true, pending: draft))
                    let other = try XCTUnwrap(stack.readSites(settings).last)
                    let otherStore = GenerationStore(site: other, settings: settings, layout: stack.layout)
                    var otherDraft = Generation(site: other.id, database: "lw_other", id: UUID().uuidString.lowercased(),
                                                parent: nil, sha256: digest.sha256, size: digest.size, createdAt: Date(),
                                                host: "test", product: "MariaDB", version: "11.8", appVersion: "0.7.1", complete: true)
                    otherDraft.creationId = other.creationId
                    try fs.copyItem(at: pending, to: otherStore.staged(otherDraft.id))
                    try otherStore.write(GenerationState(unsaved: true, pending: otherDraft))
                    let otherBytes = try Data(contentsOf: otherStore.stateFile)
                    var interrupted = LocalStack(home: stack.layout.root)
                    interrupted.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                    let target = stack.layout.backups.appending(path: "trash-fixture")
                    func trash(_ source: URL) throws -> URL? {
                        try fs.moveItem(at: source, to: target)
                        return target
                    }
                    XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true, trash: trash)) {
                        XCTAssertTrue($0 is DeletionInterruption, "\(point): \($0)")
                    }
                    XCTAssertEqual(try stack.interruptedDeletions(), ["demo"], point)
                    XCTAssertEqual(try stack.dashboard()?.interruptedDeletions, ["demo"])
                    XCTAssertThrowsError(try interrupted.resumeDeletion(id: "demo", trash: trash)) {
                        XCTAssertTrue($0 is DeletionInterruption, "\(point): \($0)")
                    }
                    let reviewed = try Localization.$languageOverride.withValue("en") {
                        try stack.resumeDeletionPlan(id: "demo")
                    }
                    try Localization.$languageOverride.withValue("ja") {
                        try stack.resumeDeletion(id: "demo", planToken: XCTUnwrap(reviewed.token), trash: trash)
                    }
                    XCTAssertTrue(try stack.interruptedDeletions().isEmpty, point)
                    XCTAssertTrue(entryIsMissing(store.stateFile) && entryIsMissing(pending) && entryIsMissing(store.folder))
                    XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
                    XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
                    XCTAssertFalse(entryIsMissing(target))
                    XCTAssertEqual(try stack.readSites(settings), [other])
                    XCTAssertEqual(try Data(contentsOf: otherStore.stateFile), otherBytes)
                    XCTAssertEqual(try fileDigest(otherStore.staged(otherDraft.id)).sha256, digest.sha256)
                    XCTAssertNotNil(try stack.siteDatabaseConnection(id: other.id))
                    XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_other")))
                    try stack.createSite(id: "demo", kind: .php, database: true)
                    XCTAssertNotEqual(try stack.readSites(settings).last?.creationId, site.creationId)
                }
            }
        }
    }

    func testUncertainDeletionStopsForReplacementAndSharedDatabaseReference() throws {
        for replacement in [true, false] {
            try withFixture { stack, settings in
                try stack.createSite(id: "demo", kind: .php, database: true)
                let site = try XCTUnwrap(stack.readSites(settings).first)
                let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "after-registration" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true))
                let new = Site(id: replacement ? "demo" : "other", name: "new", path: replacement ? "replacement" : site.path,
                               kind: .php, database: site.database, php: site.php, creationId: UUID())
                try encode([new], to: settings.sites)
                if replacement {
                    try Database(settings: settings, layout: stack.layout).prepare([new])
                    try GenerationStore(site: new, settings: settings, layout: stack.layout).write(GenerationState(unsaved: true))
                }
                let bytes = try Data(contentsOf: store.stateFile)
                func resume() throws {
                    try stack.resumeDeletion(id: site.id) { _ in XCTFail("replacement folder"); return nil }
                }
                XCTAssertThrowsError(try resume())
                XCTAssertEqual(try stack.interruptedDeletions(), [site.id])
                XCTAssertEqual(try stack.readSites(settings), [new])
                XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
                XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
                if replacement {
                    XCTAssertEqual(try Data(contentsOf: store.stateFile), bytes)
                    XCTAssertNotNil(try stack.siteDatabaseConnection(id: new.id))
                }
            }
        }
    }

    func testDeletionResumesOnlyWithConfirmedRegistrationStateAcrossJournalFormats() throws {
        for oldFormat in [false, true] {
            for point in ["before-publication", "before-registration", "after-registration"] {
                for restoreRow in point == "after-registration" ? [false, true] : [false] {
                    try withFixture { stack, settings in
                        try stack.createSite(id: "demo", kind: .php, database: true)
                        let registration = try Data(contentsOf: settings.sites)
                        var interrupted = stack
                        interrupted.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                        let moved = stack.layout.backups.appending(path: "trash-fixture")
                        XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true) { _ in
                            XCTFail("unexpected trash during interruption")
                            return nil
                        }) { XCTAssertTrue($0 is DeletionInterruption) }
                        let record = try XCTUnwrap(stack.deletionRecords().first)
                        let journal = record.file(stack.layout)
                        if point == "after-registration" { XCTAssertEqual(record.step, .registrationRemoving) }
                        if oldFormat {
                            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
                            json.removeValue(forKey: "registrationNotStarted")
                            if record.step == .registrationRemoving { json["step"] = "registration" }
                            try JSONSerialization.data(withJSONObject: json).write(to: journal, options: .atomic)
                        }
                        if restoreRow { try registration.write(to: settings.sites, options: .atomic) }
                        let db = stack.layout.data.appending(path: "lw_demo")
                        let account = stack.layout.data.appending(path: "lw_demo-user")
                        let folder = settings.htdocs.appending(path: "demo")
                        let plan = try stack.resumeDeletionPlan(id: "demo")
                        let blocked = restoreRow || (oldFormat && point == "before-registration")
                        XCTAssertEqual(plan.blocked != nil, blocked)
                        if blocked {
                            for language in ["ja", "en"] {
                                try Localization.$languageOverride.withValue(language) {
                                    XCTAssertThrowsError(try stack.resumeDeletion(id: "demo") { _ in
                                        XCTFail("uncertain registration forbids trash")
                                        return nil
                                    }) {
                                        XCTAssertTrue($0.localizedDescription.contains("sites.json"))
                                        XCTAssertTrue($0.localizedDescription.contains("demo (demo, DB: lw_demo)"))
                                    }
                                }
                            }
                            XCTAssertFalse(entryIsMissing(folder))
                            XCTAssertFalse(entryIsMissing(db))
                            XCTAssertFalse(entryIsMissing(account))
                            XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
                            XCTAssertFalse(entryIsMissing(journal))
                            try stack.discardDeletionRecord(id: "demo", planToken: XCTUnwrap(plan.token))
                            XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
                            XCTAssertFalse(entryIsMissing(folder))
                            XCTAssertFalse(entryIsMissing(db))
                            XCTAssertFalse(entryIsMissing(account))
                            try stack.deleteSite(id: "demo")
                        } else {
                            try stack.resumeDeletion(id: "demo", planToken: XCTUnwrap(plan.token)) {
                                try fs.moveItem(at: $0, to: moved)
                                return moved
                            }
                            XCTAssertFalse(entryIsMissing(moved))
                            XCTAssertTrue(entryIsMissing(db))
                            XCTAssertTrue(entryIsMissing(account))
                        }
                        XCTAssertTrue(entryIsMissing(journal))
                        XCTAssertTrue(try stack.readSites(settings).isEmpty)
                    }
                }
            }
        }
    }

    func testDeletionWithoutRegistrationSkipsMissingOrReplacedFolder() throws {
        for stage in ["confirmed", "removing", "legacy"] {
            for replaceFolder in [false, true] {
                for ownsDatabase in [false, true] {
                    try withFixture { stack, settings in
                        let context = "\(stage), replacement: \(replaceFolder), DB ownership: \(ownsDatabase)"
                        try stack.createSite(id: "demo", kind: .php, database: true)
                        let site = try XCTUnwrap(stack.readSites(settings).first)
                        let folder = settings.htdocs.appending(path: site.path)
                        let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
                        var interrupted = stack
                        let point = stage == "confirmed" ? "before-registration" : "after-registration"
                        interrupted.deletionCheckpoint = { if $0 == point { throw DeletionInterruption() } }
                        XCTAssertThrowsError(try interrupted.deleteSite(id: site.id, deleteFolder: true) { _ in
                            XCTFail("unexpected trash before interruption: \(context)")
                            return nil
                        }) { XCTAssertTrue($0 is DeletionInterruption) }
                        let record = try XCTUnwrap(stack.deletionRecords().first)
                        let journal = record.file(stack.layout)
                        if stage == "confirmed" { try encode([Site](), to: settings.sites) }
                        if stage == "legacy" {
                            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
                            json.removeValue(forKey: "registrationNotStarted")
                            json["step"] = "registration"
                            try JSONSerialization.data(withJSONObject: json).write(to: journal, options: .atomic)
                        }
                        try fs.moveItem(at: folder, to: stack.layout.backups.appending(path: "original-folder"))
                        let marker = folder.appending(path: "replacement.txt")
                        if replaceFolder {
                            try directory(folder)
                            try save("replacement", to: marker)
                        }
                        if !ownsDatabase {
                            let state = try Data(contentsOf: store.stateFile)
                            try (state + Data("\n".utf8)).write(to: store.stateFile, options: .atomic)
                        }

                        let plan = try stack.resumeDeletionPlan(id: site.id)
                        XCTAssertNil(plan.blocked, context)
                        try stack.resumeDeletion(id: site.id, planToken: XCTUnwrap(plan.token)) { _ in
                            XCTFail("unexpected trash on resume: \(context)")
                            return nil
                        }
                        XCTAssertTrue(entryIsMissing(journal), context)
                        XCTAssertTrue(try stack.readSites(settings).isEmpty, context)
                        if replaceFolder {
                            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "replacement", context)
                        } else {
                            XCTAssertTrue(entryIsMissing(folder), context)
                        }
                        XCTAssertEqual(entryIsMissing(stack.layout.data.appending(path: "lw_demo")), ownsDatabase, context)
                        XCTAssertEqual(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")), ownsDatabase, context)
                    }
                }
            }
        }
    }

    func testChangedFolderStillPreventsRegistrationRemovalAndAllowsDiscard() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let registration = try Data(contentsOf: settings.sites)
            let folder = settings.htdocs.appending(path: "demo")
            var interrupted = stack
            interrupted.deletionCheckpoint = { if $0 == "before-registration" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true)) {
                XCTAssertTrue($0 is DeletionInterruption)
            }
            try fs.moveItem(at: folder, to: stack.layout.backups.appending(path: "original-folder"))
            try directory(folder)
            let marker = folder.appending(path: "replacement.txt")
            try save("replacement", to: marker)
            XCTAssertThrowsError(try stack.resumeDeletion(id: "demo") { _ in
                XCTFail("changed folder should stop deletion")
                return nil
            }) { XCTAssertEqual($0.localizedDescription, coreText("deletionRecovery.site-folder-changed")) }

            let plan = try stack.resumeDeletionPlan(id: "demo")
            XCTAssertNil(plan.blocked)
            XCTAssertThrowsError(try stack.discardDeletionRecord(id: "demo", planToken: UUID()))
            XCTAssertEqual(try stack.interruptedDeletions(), ["demo"])
            try stack.discardDeletionRecord(id: "demo", planToken: XCTUnwrap(plan.token))
            XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
            XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "replacement")
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
        }
    }

    func testResumedDeletionStopsWhenOriginalRegistrationReturns() throws {
        for step: DeletionStep in [.trash, .database, .account] {
            try withFixture { stack, settings in
                try stack.createSite(id: "demo", kind: .php, database: true)
                let original = try Data(contentsOf: settings.sites)
                let folder = settings.htdocs.appending(path: "demo")
                let schema = stack.layout.data.appending(path: "lw_demo")
                let account = stack.layout.data.appending(path: "lw_demo-user")
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "before-\(step.rawValue)" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: step == .trash) { _ in
                    XCTFail("Folder should remain at this boundary")
                    return nil
                }) { XCTAssertTrue($0 is DeletionInterruption) }
                XCTAssertTrue(try stack.readSites(settings).isEmpty)
                try original.write(to: settings.sites, options: .atomic)

                XCTAssertThrowsError(try stack.resumeDeletion(id: "demo") { _ in
                    XCTFail("Restored registration still uses the folder")
                    return nil
                }) { XCTAssertTrue($0 is DeletionFolderConflict) }
                XCTAssertEqual(try Data(contentsOf: settings.sites), original)
                XCTAssertEqual(try stack.deletionRecords().first?.step, step)
                XCTAssertFalse(entryIsMissing(folder))
                XCTAssertEqual(entryIsMissing(schema), step == .account)
                XCTAssertFalse(entryIsMissing(account))
            }
        }
    }

    func testResumedDeletionKeepsDatabaseAndAccountReferencedFromDifferentFolder() throws {
        for id in ["demo", "other"] {
            try withFixture { stack, settings in
                try stack.createSite(id: "demo", kind: .php, database: true)
                let old = try XCTUnwrap(stack.readSites(settings).first)
                let store = GenerationStore(site: old, settings: settings, layout: stack.layout)
                try store.write(GenerationState(unsaved: false))
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "before-database" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: old.id)) { XCTAssertTrue($0 is DeletionInterruption) }
                let record = try XCTUnwrap(stack.deletionRecords().first)
                XCTAssertEqual(record.step, .database)
                XCTAssertNotNil(record.backupHash)
                let new = Site(id: id, name: "New", path: "different", kind: .php,
                               database: old.database, php: old.php, creationId: UUID())
                try directory(settings.htdocs.appending(path: new.path))
                try encode([new], to: settings.sites)
                XCTAssertEqual(try store.state().creationId, old.creationId)

                try stack.resumeDeletion(id: old.id)
                XCTAssertEqual(try stack.readSites(settings), [new])
                XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
                XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
                XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo-user")))
            }
        }
    }

    func testInitialDeletionDoesNotRestoreOldDumpWhenFolderConflictAppearsAfterDrop() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let old = try XCTUnwrap(stack.readSites(settings).first)
            let new = Site(id: old.id, name: "New", path: old.path, kind: .php,
                           database: old.database, php: old.php, creationId: UUID())
            let schema = stack.layout.data.appending(path: "lw_demo")
            let account = stack.layout.data.appending(path: "lw_demo-user")
            var interrupted = stack
            interrupted.deletionCheckpoint = { point in
                if point == "before-account" {
                    XCTAssertTrue(entryIsMissing(schema))
                    try encode([new], to: settings.sites)
                }
            }

            try Localization.$languageOverride.withValue("en") {
                XCTAssertThrowsError(try interrupted.deleteSite(id: old.id)) { error in
                    XCTAssertTrue(error is DeletionFolderConflict)
                    XCTAssertTrue(error.localizedDescription.contains("another registration"))
                }
            }
            let record = try XCTUnwrap(stack.deletionRecords().first)
            XCTAssertEqual(record.step, .account)
            XCTAssertFalse(entryIsMissing(record.backup(stack.layout)))
            XCTAssertTrue(entryIsMissing(schema))
            XCTAssertFalse(entryIsMissing(account))
            XCTAssertFalse(entryIsMissing(settings.htdocs.appending(path: old.path)))
            XCTAssertEqual(try stack.readSites(settings), [new])
        }
    }

    func testResumeDeletionPreservesFoldersAndDatabasesAfterOverlappingRegistration() throws {
        for path in ["GROUP/DEMO", "GROUP", "GROUP/DEMO/child"] {
            try withFixture { stack, settings in
                guard try settings.htdocs.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                    .volumeSupportsCaseSensitiveNames == false else {
                    throw XCTSkip("Requires a case-insensitive fixture volume")
                }
                try stack.createSite(id: "demo", path: "group/demo", kind: .php, database: true)
                try stack.createSite(id: "other", kind: .php, database: true)
                let original = try XCTUnwrap(stack.readSites(settings).first)
                let folder = settings.htdocs.appending(path: original.path)
                try directory(folder.appending(path: "child"))
                try save("marker", to: folder.appending(path: "fixture.php"))

                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "before-trash" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: original.id, deleteFolder: true) { _ in
                    XCTFail("Interrupted before trashing")
                    return nil
                }) { XCTAssertTrue($0 is DeletionInterruption) }
                XCTAssertEqual(try stack.deletionRecords().first?.step, .trash)

                var rows = try registrations(settings)
                XCTAssertEqual(rows.count, 1)
                rows[0]["path"] = path
                rows[0]["future"] = "keep this field"
                try writeRegistrations(rows, settings)
                let registry = try Data(contentsOf: settings.sites)
                let otherConnection = try Data(contentsOf: siteConfig("other", layout: stack.layout))
                for (language, expected) in [("ja", "別の登録"), ("en", "another registration")] {
                    try Localization.$languageOverride.withValue(language) {
                        let plan = try stack.resumeDeletionPlan(id: original.id)
                        XCTAssertThrowsError(try stack.resumeDeletion(id: original.id, planToken: XCTUnwrap(plan.token)) { _ in
                            XCTFail("Conflicting folder \(path) was sent to Trash")
                            return nil
                        }) { error in
                            XCTAssertTrue(error.localizedDescription.contains(expected))
                            XCTAssertTrue(error.localizedDescription.contains(original.path))
                        }
                    }
                }
                XCTAssertEqual(try stack.deletionRecords().first?.step, .trash)
                XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
                XCTAssertEqual(try Data(contentsOf: siteConfig("other", layout: stack.layout)), otherConnection)
                XCTAssertEqual(try String(contentsOf: folder.appending(path: "fixture.php"), encoding: .utf8), "marker")
                XCTAssertFalse(entryIsMissing(settings.htdocs.appending(path: path)))
                for database in ["lw_demo", "lw_other"] {
                    XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: database)))
                    XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "\(database)-user")))
                }
            }
        }
    }

    #endif

    func testDeletionPathOverlapUsesVolumeCaseRules() {
        for path in ["GROUP/DEMO", "GROUP", "GROUP/DEMO/child"] {
            XCTAssertTrue(deletionPathsOverlap("group/demo", path, caseSensitive: false))
            XCTAssertFalse(deletionPathsOverlap("group/demo", path, caseSensitive: true))
            XCTAssertTrue(deletionPathsOverlap("group/demo", path.lowercased(), caseSensitive: true))
        }
        XCTAssertFalse(deletionPathsOverlap("group/demo", "group/demolition", caseSensitive: false))
    }

    func testDetachKeepsAllSourcesWhenDumpVerificationFails() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let old = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: old, settings: settings, layout: stack.layout)
            let id = UUID().uuidString.lowercased()
            try save("local pending", to: store.staged(id))
            let hash = try fileDigest(store.staged(id))
            let pending = Generation(site: old.id, database: "lw_demo", id: id, parent: nil, sha256: hash.sha256,
                                     size: hash.size, createdAt: Date(), host: "", product: "MariaDB", version: "",
                                     appVersion: "", complete: true)
            try store.write(GenerationState(unsaved: true, pending: pending))
            var new = old
            new.creationId = UUID()
            try encode([new], to: settings.sites)
            let plan = try stack.localArchivePlan(id: old.id)
            let files = [settings.sites, store.stateFile, store.staged(id), siteConfig(old.id, layout: stack.layout),
                         stack.layout.account, stack.layout.data.appending(path: "lw_demo"),
                         stack.layout.data.appending(path: "lw_demo-user")]
            let before = try files.map { try Data(contentsOf: $0) }
            try executable(settings.maria.appending(path: "bin/mariadb-dump"), "echo incomplete")
            XCTAssertThrowsError(try stack.archiveLocalData(id: old.id, confirmedPlan: plan)) {
                XCTAssertTrue($0.localizedDescription.contains("完了行"))
            }
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        }
    }

    func testDetachRecognizesCommittedRestoreFromReplacedSite() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let original = try XCTUnwrap(stack.readSites(settings).first)
            let candidate = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(candidate)
            let journal: [String: Any] = [
                "site": original.id, "candidate": candidate.lastPathComponent,
                "candidateInode": try stack.inode(stack.layout.data), "originalInode": try stack.inode(candidate),
                "state": ["creationId": try XCTUnwrap(original.creationId).uuidString, "database": "lw_demo", "unsaved": true]
            ]
            let bytes = try JSONSerialization.data(withJSONObject: journal)
            try bytes.write(to: stack.restoreFile)
            var replacement = original
            replacement.creationId = UUID()
            try encode([replacement], to: settings.sites)
            XCTAssertThrowsError(try stack.recoverRestore()) { XCTAssertTrue($0 is CreationMismatch) }
            XCTAssertEqual(try Data(contentsOf: stack.restoreFile), bytes)
            let backup = try stack.archiveLocalData(id: original.id)
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
            XCTAssertEqual(try Data(contentsOf: backup.appending(path: ".restore.json")), bytes)
            XCTAssertFalse(entryIsMissing(candidate))
            XCTAssertEqual(try stack.readSites(settings), [replacement])
        }
    }

    func testOrphanRestoreCanBeArchivedWhileAnotherSiteSaves() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let original = try XCTUnwrap(stack.readSites(settings).first)
            let candidate = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(candidate)
            let journal: [String: Any] = [
                "site": original.id, "candidate": candidate.lastPathComponent,
                "candidateInode": try stack.inode(stack.layout.data), "originalInode": try stack.inode(candidate),
                "state": ["creationId": try XCTUnwrap(original.creationId).uuidString, "database": "lw_demo", "unsaved": true]
            ]
            let bytes = try JSONSerialization.data(withJSONObject: journal)
            try bytes.write(to: stack.restoreFile)
            let replacement = Site(id: "other", name: "Other", path: "other", kind: .staticSite, database: nil)
            try encode([replacement], to: settings.sites)
            // The fixture marks this XCTest process as the fake database server.
            let serviceFile = stack.layout.record("mariadb")
            let service = try Data(contentsOf: serviceFile)
            try removeIfPresent(serviceFile)
            XCTAssertNoThrow(try stack.save(site: replacement.id))
            try service.write(to: serviceFile)
            XCTAssertEqual(try Data(contentsOf: stack.restoreFile), bytes)
            let backup = try stack.archiveLocalData(id: original.id)
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
            XCTAssertEqual(try Data(contentsOf: backup.appending(path: ".restore.json")), bytes)
            XCTAssertFalse(entryIsMissing(candidate))
            XCTAssertEqual(try stack.readSites(settings), [replacement])
        }
    }

    #if DEBUG
    func testReplayLeavesPendingClaimedByAnotherSiteAfterStateMove() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            let id = UUID().uuidString.lowercased()
            try save("keep", to: store.staged(id))
            let hash = try fileDigest(store.staged(id))
            try store.write(GenerationState(pending: Generation(site: "demo", database: "lw_demo", id: id,
                parent: nil, sha256: hash.sha256, size: hash.size, createdAt: Date(), host: "", product: "",
                version: "", appVersion: "", complete: true)))
            var interrupted = stack
            interrupted.deletionCheckpoint = { if $0 == "after-state" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try interrupted.deleteSite(id: site.id))
            let other = stack.layout.state.appending(path: "other.json")
            try encode(["pending": ["id": id, "site": "other", "database": "lw_other"]], to: other)
            try stack.resumeDeletion(id: site.id)
            XCTAssertEqual(try fileDigest(store.staged(id)).sha256, hash.sha256)
            XCTAssertFalse(entryIsMissing(other))
            XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
        }
    }

    #endif

    func testDeletionTokenAcceptsAnotherLanguageButRejectsDifferentFlags() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .staticSite)
            let english = try Localization.$languageOverride.withValue("en") {
                try stack.siteDeletionPlan(id: "demo", remember: true)
            }
            let token = try XCTUnwrap(english.token)
            let original = try Data(contentsOf: settings.sites)
            try Localization.$languageOverride.withValue("ja") {
                XCTAssertNotEqual(try stack.siteDeletionPlan(id: "demo").removes,
                                  Localization.$languageOverride.withValue("en") { english.removes })
                XCTAssertThrowsError(try stack.deleteSite(id: "demo", deleteFolder: true, planToken: token,
                                                          trash: { _ in XCTFail("Stale plan moved the folder"); return nil })) {
                    XCTAssertEqual($0.localizedDescription, coreText("operationPlan.plan-changed-reopen-plan"))
                }
                XCTAssertEqual(try Data(contentsOf: settings.sites), original)
                try stack.deleteSite(id: "demo", planToken: token)
            }
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
            XCTAssertFalse(entryIsMissing(settings.htdocs.appending(path: "demo")))
        }
    }

    func testLegacyDeletionPlanRequiresReviewWhenItLacksConditions() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .staticSite)
            let plan = try stack.siteDeletionPlan(id: "demo", remember: true)
            let file = stack.layout.state.appending(path: ".delete-plan-demo.json")
            let token = try XCTUnwrap(plan.token)
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var legacy = row
            legacy["conditions"] = nil
            legacy["removes"] = plan.removes
            legacy["keeps"] = plan.keeps
            legacy["canTrashFolder"] = plan.canTrashFolder
            try JSONSerialization.data(withJSONObject: legacy).write(to: file)
            XCTAssertEqual(try decode(SiteDeletionPlan.self, from: file).token, token)
            XCTAssertThrowsError(try stack.deleteSite(id: "demo", planToken: token)) {
                XCTAssertEqual($0.localizedDescription, coreText("operationPlan.plan-changed-reopen-plan"))
            }
            XCTAssertEqual(try stack.readSites(settings).map(\.id), ["demo"])
        }
    }

    func testRememberedCLIPlanRejectsRecreatedRegistration() throws {
        try withFixture { stack, settings in
            try stack.addSite(id: "demo", path: "demo", kind: .staticSite, php: nil, database: false)
            let token = try XCTUnwrap(stack.siteDeletionPlan(id: "demo", remember: true).token)
            try stack.deleteSite(id: "demo")
            try stack.addSite(id: "demo", path: "demo", kind: .staticSite, php: nil, database: false)
            let new = try Data(contentsOf: settings.sites)
            XCTAssertThrowsError(try stack.deleteSite(id: "demo", planToken: token))
            XCTAssertEqual(try Data(contentsOf: settings.sites), new)
            let renewed = try XCTUnwrap(stack.siteDeletionPlan(id: "demo", remember: true).token)
            try stack.deleteSite(id: "demo", planToken: renewed)
        }
    }

    #if DEBUG
    func testLegacyIdentityAdoptionAndRegistryRetry() throws {
        try withFixture { stack, settings in
            let legacy = Site(id: "demo", name: "demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
            let other = Site(id: "other", name: "other", path: "other", kind: .staticSite, database: nil)
            try encode([legacy, other], to: settings.sites)
            let expected = try SiteRegistry(settings).registration(at: 0)
            let winner = UUID()
            var writes = 0
            try SiteRegistry.Writer(beforeWrite: {
                writes += 1
                var rows = try self.registrations(settings)
                rows[0]["creationId"] = winner.uuidString
                rows[0]["creationOrigin"] = "legacy"
                try self.writeRegistrations(rows, settings)
            }).apply(.identify(UUID(), matching: expected), id: "demo", in: settings)
            let tagged = try SiteRegistry.identified(legacy, in: settings)
            XCTAssertEqual(tagged.creationId, winner)
            XCTAssertEqual(writes, 1)
            let registration = try SiteRegistry(settings).registration(at: 0)
            var calls = 0
            try SiteRegistry.Writer(beforeWrite: {
                calls += 1
                if calls == 1 {
                    var rows = try self.registrations(settings)
                    rows[1]["future"] = "retained"
                    try self.writeRegistrations(rows, settings)
                }
            }).apply(.setPHP("8.3", matching: registration), id: "demo", in: settings)
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(try registrations(settings)[1]["future"] as? String, "retained")
        }
    }
    #endif

    func testArchiveRequiresExclusiveLocalConnectionOrState() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "former", kind: .php, database: true)
            let old = try XCTUnwrap(stack.readSites(settings).first)
            let normal = try XCTUnwrap(stack.dashboard()?.sites.first)
            XCTAssertFalse(normal.canAdoptLocalData)
            XCTAssertFalse(normal.canArchiveLocalData)
            var recreated = old
            recreated.creationId = UUID()
            try encode([recreated], to: settings.sites)
            let mismatched = try XCTUnwrap(stack.dashboard()?.sites.first)
            XCTAssertFalse(mismatched.canAdoptLocalData)
            XCTAssertTrue(mismatched.canArchiveLocalData)
            let new = Site(id: "demo", name: "new", path: "demo", kind: .php,
                           database: old.database, php: old.php, creationId: UUID())
            try encode([new], to: settings.sites)
            try encode(GenerationState(unsaved: true), to: stack.layout.state.appending(path: "former.json"))
            XCTAssertNil(try stack.localArchivePlan(id: new.id).database)
            try fs.copyItem(at: siteConfig(old.id, layout: stack.layout), to: siteConfig(new.id, layout: stack.layout))
            let (plan, reason) = try Localization.$languageOverride.withValue("en") {
                let plan = try stack.localArchivePlan(id: new.id, remember: true)
                return (plan, plan.retainedReason)
            }
            XCTAssertNil(plan.database)
            XCTAssertNotNil(reason)
            _ = try Localization.$languageOverride.withValue("ja") {
                XCTAssertNotEqual(plan.retainedReason, reason)
                return try stack.archiveLocalData(id: new.id, planToken: XCTUnwrap(plan.token))
            }
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_former")))
            XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_former-user")))
            XCTAssertFalse(entryIsMissing(siteConfig(old.id, layout: stack.layout)))
        }
    }

    func testConsumedConfirmationCannotDeleteRecreatedSite() throws {
        try withFixture { stack, _ in
            try stack.createSite(id: "demo", kind: .staticSite)
            let token = try XCTUnwrap(stack.siteDeletionPlan(id: "demo", remember: true).token)
            try stack.deleteSite(id: "demo", planToken: token)
            try stack.createSite(id: "demo", kind: .staticSite, existingFolder: true)
            XCTAssertThrowsError(try stack.deleteSite(id: "demo", planToken: token))
        }
    }

    func testInitWaitsForRegistryInUsedShare() throws {
        try withFixture { stack, settings in
            try removeIfPresent(settings.sites)
            try directory(settings.dumps.appending(path: "old"))
            let fresh = LocalStack(home: stack.layout.root.deletingLastPathComponent().appending(path: "fresh"))
            XCTAssertThrowsError(try fresh.initialize(sharedRoot: settings.sharedRoot))
            XCTAssertTrue(entryIsMissing(settings.sites))
        }
    }

    #if DEBUG
    func testWordPressTrashRechecksAfterReviewAndImmediatelyBeforeMoving() throws {
        for atTrash in [false, true] {
            for change in ["overlap", "link", "parent-link", "replacement", "missing-marker"] {
                try withFixture { stack, settings in
                    let parent = settings.htdocs.appending(path: "group")
                    let folder = parent.appending(path: "blog")
                    let marker = folder.appending(path: "wp-load.php")
                    try directory(folder)
                    try save("original", to: marker)
                    try stack.addSite(id: "demo", path: "group/blog", kind: .wordpress, php: "8.3", database: false)
                    let plan = try stack.siteDeletionPlan(id: "demo", deleteFolder: true)
                    let relocated = settings.htdocs.appending(path: "relocated")
                    @Sendable func changeFolder() throws {
                        switch change {
                        case "overlap":
                            let peer = Site(id: "peer", name: "Peer", path: "group", kind: .staticSite, database: nil, php: nil)
                            let current = try decode([Site].self, from: settings.sites)
                            try encode(current + [peer], to: settings.sites)
                        case "parent-link":
                            try fs.moveItem(at: parent, to: relocated)
                            try fs.createSymbolicLink(at: parent, withDestinationURL: relocated)
                        case "link", "replacement":
                            try fs.moveItem(at: folder, to: relocated)
                            if change == "link" {
                                try fs.createSymbolicLink(at: folder, withDestinationURL: relocated)
                            } else {
                                try directory(folder)
                                try save("replacement", to: marker)
                            }
                        default:
                            try fs.moveItem(at: marker, to: relocated)
                        }
                    }
                    var deleting = stack
                    if atTrash {
                        deleting.deletionCheckpoint = { if $0 == "before-trash" { try changeFolder() } }
                    } else {
                        try changeFolder()
                    }
                    XCTAssertThrowsError(try deleting.deleteSite(id: "demo", deleteFolder: true, confirmedPlan: plan) { _ in
                        XCTFail("A changed folder reached the Trash callback: \(change), at trash: \(atTrash)")
                        return nil
                    }) { error in
                        let text = error.localizedDescription
                        switch change {
                        case "overlap":
                            XCTAssertTrue(text.contains("peer") || text.contains("別の登録"), text)
                        case "link", "parent-link":
                            XCTAssertTrue(text.contains("シンボリックリンク"), text)
                        case "replacement", "missing-marker":
                            XCTAssertTrue(text.contains("変わりました") || text.contains("開き直し") || text.contains("WordPress のフォルダと確認できません"), text)
                        default:
                            XCTFail(text)
                        }
                    }
                    XCTAssertFalse(entryIsMissing(folder))
                    if change == "replacement" {
                        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "replacement")
                    }
                }
            }
        }
    }

    func testWordPressTrashResumesAcrossMoveAndOldJournalCannotMoveExistingFolder() throws {
        for point in ["before-trash", "after-trash", "legacy-journal"] {
            try withFixture { stack, settings in
                let folder = settings.htdocs.appending(path: "blog")
                try directory(folder)
                try save("fixture", to: folder.appending(path: "wp-config.php"))
                try stack.addSite(id: "demo", path: "blog", kind: .wordpress, php: "8.3", database: false)
                let plan = try stack.siteDeletionPlan(id: "demo", deleteFolder: true)
                let target = stack.layout.backups.appending(path: "trash-fixture")
                var trashCalls = 0
                func trash(_ folder: URL) throws -> URL? {
                    trashCalls += 1
                    try fs.moveItem(at: folder, to: target)
                    return target
                }
                var interrupted = stack
                interrupted.deletionCheckpoint = {
                    if $0 == point || ($0 == "before-trash" && point == "legacy-journal") { throw DeletionInterruption() }
                }
                XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true, confirmedPlan: plan, trash: trash)) {
                    XCTAssertTrue($0 is DeletionInterruption)
                }
                if point == "legacy-journal" {
                    let record = try XCTUnwrap(stack.deletionRecords().first)
                    let file = record.file(stack.layout)
                    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                    XCTAssertNotNil(json.removeValue(forKey: "wordpressTrashReviewed"))
                    try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
                }
                let review = try stack.resumeDeletionPlan(id: "demo")
                try stack.resumeDeletion(id: "demo", planToken: XCTUnwrap(review.token), trash: trash)
                XCTAssertEqual(trashCalls, point == "legacy-journal" ? 0 : 1)
                XCTAssertEqual(entryIsMissing(folder), point != "legacy-journal")
                XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
            }
        }
    }

    func testWordPressTrashChecksPendingDeletionOfAnotherSite() throws {
        try withFixture { stack, settings in
            let folder = settings.htdocs.appending(path: "blog")
            try directory(folder)
            try save("fixture", to: folder.appending(path: "wp-load.php"))
            try stack.addSite(id: "peer", path: "blog", kind: .wordpress, php: "8.3", database: false)
            var interrupted = stack
            interrupted.deletionCheckpoint = { if $0 == "before-trash" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try interrupted.deleteSite(id: "peer")) { XCTAssertTrue($0 is DeletionInterruption) }
            try stack.addSite(id: "demo", path: "blog", kind: .wordpress, php: "8.3", database: false)
            let plan = try stack.siteDeletionPlan(id: "demo", deleteFolder: true)
            XCTAssertFalse(plan.canTrashFolder)
            XCTAssertTrue(plan.keeps.contains { $0.contains("peer") && $0.contains("中断した削除") })
            try stack.deleteSite(id: "demo", deleteFolder: true, confirmedPlan: plan) { _ in
                XCTFail("An unfinished deletion also uses the folder")
                return nil
            }
            XCTAssertFalse(entryIsMissing(folder))
            XCTAssertEqual(try stack.interruptedDeletions(), ["peer"])
        }
    }

    func testTrashRollbackDoesNotRestoreIntoRecreatedRegistration() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .staticSite)
            var interrupted = stack
            interrupted.deletionCheckpoint = { if $0 == "after-trash" { throw LocalWebError("failure") } }
            let target = stack.layout.backups.appending(path: "trashed")
            let original = try XCTUnwrap(stack.readSites(settings).first)
            var replacement = original
            replacement.creationId = UUID()
            XCTAssertThrowsError(try interrupted.deleteSite(id: "demo", deleteFolder: true) { folder in
                try fs.moveItem(at: folder, to: target)
                try encode([replacement], to: settings.sites)
                return target
            }) { XCTAssertTrue($0.localizedDescription.contains(target.path)) }
            XCTAssertTrue(entryIsMissing(settings.htdocs.appending(path: original.path)))
            XCTAssertFalse(entryIsMissing(target))
        }
    }

    func testLateFinderOnlyFolderIsArchivedBeforeRecreation() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "old", kind: .php, database: true)
            var interrupted = stack
            interrupted.deletionCheckpoint = { if $0 == "before-cleanup" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try interrupted.deleteSite(id: "old"))
            let journal = try XCTUnwrap(stack.deletionRecords().first)
            let folder = settings.dumps.appending(path: "old")
            try directory(folder)
            try save("finder", to: folder.appending(path: ".DS_Store"))
            try stack.resumeDeletion(id: "old")
            XCTAssertTrue(entryIsMissing(folder))
            XCTAssertEqual(try String(contentsOf: journal.archive.appending(path: ".DS_Store"), encoding: .utf8), "finder")
            try stack.createSite(id: "old", kind: .php, database: true, existingFolder: true)
        }
    }

    func testLateGenerationAndCorruptSiblingDuringResume() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            var interrupted = stack
            interrupted.deletionCheckpoint = { if $0 == "before-cleanup" { throw DeletionInterruption() } }
            XCTAssertThrowsError(try interrupted.deleteSite(id: site.id))
            let journal = try XCTUnwrap(stack.deletionRecords().first)
            try directory(store.folder)
            let id = UUID().uuidString
            try save("late", to: store.archive(id))
            let digest = try fileDigest(store.archive(id))
            var manifest = Generation(site: site.id, database: "lw_demo", id: id, parent: "already-archived-parent",
                                      sha256: digest.sha256, size: digest.size, createdAt: Date(), host: "Mac",
                                      product: "MariaDB", version: "11", appVersion: "0.7.1", complete: true)
            let path = store.folder.appending(path: "\(id).json")
            try encode(manifest, to: path)
            XCTAssertThrowsError(try stack.resumeDeletion(id: site.id))
            manifest.creationId = site.creationId
            try save("Finder", to: store.folder.appending(path: ".DS_Store"))
            try encode(manifest, to: path)
            let broken = stack.layout.state.appending(path: ".deletion-broken.json")
            try save("{", to: broken)
            XCTAssertEqual(try stack.interruptedDeletions(), [site.id])
            XCTAssertThrowsError(try stack.createSite(id: "other", kind: .staticSite))
            try stack.resumeDeletion(id: site.id)
            XCTAssertFalse(entryIsMissing(journal.archive.appending(path: path.lastPathComponent)))
            XCTAssertFalse(entryIsMissing(broken))
        }
    }
    #endif

    func test070PublishedInitialDumpCompletesNormalSave() throws {
        try withFixture { stack, settings in
            var site = Site(id: "demo", name: "demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
            try encode([site], to: settings.sites)
            site = try SiteRegistry.identified(site, in: settings)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            try directory(store.folder)
            let id = UUID().uuidString.lowercased()
            try save("published dump", to: store.staged(id))
            try fs.copyItem(at: store.staged(id), to: store.archive(id))
            let digest = try fileDigest(store.archive(id))
            let pending = Generation(site: site.id, database: "lw_demo", id: id, parent: nil,
                sha256: digest.sha256, size: digest.size, createdAt: Date(), host: "Mac",
                product: "MariaDB", version: "11", appVersion: "0.7.0", complete: true)
            let manifest = store.folder.appending(path: "\(id).json")
            try encode(pending, to: manifest)
            let bytes = try Data(contentsOf: manifest)
            try encode(GenerationState(unsaved: true, pending: pending), to: store.stateFile)
            try removeIfPresent(stack.layout.record("mariadb"))
            XCTAssertTrue(try stack.save(site: site.id).contains(where: { $0.contains(id) }))
            XCTAssertEqual(try store.state().generation, id)
            XCTAssertEqual(try store.state().creationId, site.creationId)
            XCTAssertNil(try store.state().pending)
            XCTAssertTrue(entryIsMissing(store.staged(id)))
            XCTAssertEqual(try Data(contentsOf: manifest), bytes)
        }
    }

    func test070RecreationNeedsExplicitAdoptionAndCurrentPlanToken() throws {
        try withFixture { stack, settings in
            // A deletes and recreates "demo" while both machines still use 0.7.0.
            // B retains the original database, connection and untagged, never-saved state.
            try stack.createSite(id: "demo", kind: .php, database: true)
            var legacy = try XCTUnwrap(stack.readSites(settings).first)
            legacy.creationId = nil
            let state = stack.layout.state.appending(path: "demo.json")
            try encode(GenerationState(unsaved: true), to: state)
            try encode([legacy], to: settings.sites)
            try encode([Site](), to: settings.sites)
            let recreated = Site(id: legacy.id, name: "recreated on A", path: legacy.path, kind: legacy.kind,
                                 database: legacy.database, php: legacy.php)
            try encode([recreated], to: settings.sites)
            let tagged = try SiteRegistry.identified(recreated, in: settings)
            let store = GenerationStore(site: tagged, settings: settings, layout: stack.layout)
            let bytes = try Data(contentsOf: state)
            XCTAssertThrowsError(try store.ownedState { true })
            XCTAssertEqual(try Data(contentsOf: state), bytes)
            let invalid = UUID()
            XCTAssertThrowsError(try stack.deleteSite(id: "demo", deleteFolder: false, planToken: invalid))
            XCTAssertThrowsError(try stack.archiveLocalData(id: "demo", planToken: invalid))
            XCTAssertThrowsError(try stack.adoptLocalData(id: "demo", planToken: invalid))
            XCTAssertThrowsError(try stack.resumeDeletion(id: "demo", planToken: invalid))
            let archive = try stack.localArchivePlan(id: "demo", remember: true)
            XCTAssertEqual(archive.database, "lw_demo")
            let stale = try XCTUnwrap(stack.localAdoptionPlan(id: "demo").token)
            let token = try XCTUnwrap(stack.localAdoptionPlan(id: "demo").token)
            XCTAssertThrowsError(try stack.adoptLocalData(id: "demo", planToken: stale))
            XCTAssertEqual(try Data(contentsOf: state), bytes)
            try stack.adoptLocalData(id: "demo", planToken: token)
            XCTAssertEqual(try store.state().creationId, tagged.creationId)
            XCTAssertThrowsError(try stack.adoptLocalData(id: "demo", planToken: token))
            XCTAssertThrowsError(try stack.localAdoptionPlan(id: "demo"))
            XCTAssertThrowsError(try stack.archiveLocalData(id: "demo", planToken: XCTUnwrap(archive.token)))
        }
    }

    func testAdoptionRequiresFreshPlanAfterSharedRootChanges() throws {
        guard Discovery.brewPrefix() != nil else { throw XCTSkip("初回設定には Homebrew が必要です") }
        try withFixture { stack, settings in
            let site = Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
            try directory(settings.htdocs.appending(path: site.path))
            try encode([site], to: settings.sites)
            let state = stack.layout.state.appending(path: "demo.json")
            try encode(GenerationState(unsaved: true), to: state)
            let oldState = try Data(contentsOf: state)
            let registration = try Data(contentsOf: settings.sites)
            try removeIfPresent(stack.layout.record("mariadb"))

            let planFile = stack.layout.state.appending(path: ".adopt-plan-demo.json")
            let plan = try stack.localAdoptionPlan(id: site.id)
            let token = try XCTUnwrap(plan.token)
            XCTAssertEqual(plan.sharedRoot?.path, canonical(settings.sharedRoot).path)
            let planData = try Data(contentsOf: planFile)
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: planData) as? [String: Any])
            legacy.removeValue(forKey: "sharedRoot")
            try JSONSerialization.data(withJSONObject: legacy).write(to: planFile)
            func assertPlanChanged() {
                XCTAssertThrowsError(try stack.adoptLocalData(id: site.id, planToken: token)) {
                    XCTAssertEqual(StoredMessage($0), StoredMessage("operationPlan.plan-changed-reopen-plan"))
                }
            }
            assertPlanChanged()
            XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
            XCTAssertEqual(try Data(contentsOf: state), oldState)
            try planData.write(to: planFile)

            let destination = settings.sharedRoot.deletingLastPathComponent().appending(path: "moved")
            try fs.moveItem(at: settings.sharedRoot, to: destination)
            try stack.initialize(sharedRoot: destination)
            let newSettings = try stack.settings()
            assertPlanChanged()
            XCTAssertEqual(try Data(contentsOf: newSettings.sites), registration)
            XCTAssertEqual(try Data(contentsOf: state), oldState)

            let freshPlan = try stack.localAdoptionPlan(id: site.id)
            XCTAssertEqual(freshPlan.sharedRoot?.path, canonical(destination).path)
            try stack.adoptLocalData(id: site.id, planToken: XCTUnwrap(freshPlan.token))
            XCTAssertEqual(try stack.readSites(newSettings).first?.creationId, freshPlan.creationId)
            XCTAssertEqual(try decode(GenerationState.self, from: state).creationId, freshPlan.creationId)
        }
    }

    func testForeignGenerationRestoreErrorFollowsReaderLanguage() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            let generation = Generation(site: site.id, database: "lw_demo", id: "foreign", parent: nil,
                sha256: String(repeating: "0", count: 64), size: 1, createdAt: Date(), host: "Mac",
                product: "MariaDB", version: "11", appVersion: "0.8.0", complete: true, creationId: UUID())
            try directory(store.folder)
            try encode(generation, to: store.folder.appending(path: "foreign.json"))

            let japanese = "別の作成 ID の世代です"
            let english = "The generation belongs to another creation ID"
            for (writer, writerText, reader, readerText) in [("en", english, "ja", japanese), ("ja", japanese, "en", english)] {
                // Restore stops the recorded database on failure, so register a disposable child.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sleep")
                process.arguments = ["60"]
                try process.run()
                defer {
                    if process.isRunning { process.terminate() }
                    process.waitUntilExit()
                }
                try encode(ServiceRecord(process: XCTUnwrap(identity(process.processIdentifier)), transition: nil,
                                         error: nil, dataDirectory: FolderIdentity(stack.layout.data)),
                           to: stack.layout.record("mariadb"))
                try Localization.$languageOverride.withValue(writer) {
                    XCTAssertThrowsError(try stack.restore(site: site.id, generation: generation.id)) {
                        XCTAssertEqual($0.localizedDescription, writerText)
                    }
                }
                let record = try stack.publicationState()
                XCTAssertEqual(record.errorMessages?[site.id], StoredMessage("generations.generation-belongs-another-creation-id"))
                XCTAssertEqual(record.errors[site.id], japanese)
                try Localization.$languageOverride.withValue(reader) {
                    XCTAssertEqual(try stack.dashboard()?.sites.first?.lastError, readerText)
                }
            }
        }
    }

    func testCorruptRestoreListsHealthyRecordAndAllowsItsRecovery() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let candidate = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(candidate)
            let tx = try RestoreTransaction(site: site.id, candidate: candidate.lastPathComponent,
                                            originalInode: stack.inode(candidate), candidateInode: stack.inode(stack.layout.data),
                                            state: GenerationState(unsaved: true, creationId: site.creationId, database: site.database))
            try encode(tx, to: stack.restoreFile)
            let broken = stack.layout.state.appending(path: ".restore-broken.json")
            try save("{", to: broken)
            XCTAssertEqual(try stack.dashboard()?.interruptedRestores, [site.id])
            XCTAssertTrue(try XCTUnwrap(stack.dashboard()?.recoveryProblems.first).contains(broken.path))
            XCTAssertThrowsError(try stack.deleteSite(id: site.id))
            try stack.resumeRestore(id: site.id)
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
            XCTAssertFalse(entryIsMissing(broken))
        }
    }

    func testResumeAfterUnswappedCopyWasAlreadyRemoved() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(copy)
            let tx = try RestoreTransaction(site: site.id, candidate: copy.lastPathComponent,
                originalInode: stack.inode(stack.layout.data), candidateInode: stack.inode(copy),
                state: GenerationState(unsaved: true, creationId: site.creationId, database: site.database))
            try encode(tx, to: stack.restoreFile)
            try removeIfPresent(copy)
            try stack.resumeRestore(id: site.id)
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
            XCTAssertNotNil(owned(readRecord("mariadb", stack.layout)))
        }
    }

    func testArchiveRebindsInheritedRestoreBeforeRemovingSuccessor() throws {
        try withFixture { stack, settings in
            let data = stack.layout.data
            let a = stack.layout.backups.appending(path: "restore-\(UUID())")
            let b = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(a)
            try directory(b)
            let first = try RestoreTransaction(site: "first", candidate: a.lastPathComponent,
                originalInode: stack.inode(a), candidateInode: stack.inode(b),
                state: GenerationState(unsaved: true, creationId: UUID(), database: "lw_first"))
            let c = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(c)
            let thirdFile = stack.layout.state.appending(path: ".\(c.lastPathComponent).json")
            var third = try RestoreTransaction(site: "third", candidate: c.lastPathComponent,
                originalInode: stack.inode(c), candidateInode: stack.inode(a),
                state: GenerationState(unsaved: true, creationId: UUID(), database: "lw_third"))
            try encode(third, to: thirdFile)
            let secondFile = stack.layout.state.appending(path: ".\(b.lastPathComponent).json")
            let second = try RestoreTransaction(site: "second", candidate: b.lastPathComponent,
                originalInode: stack.inode(b), candidateInode: stack.inode(data),
                state: GenerationState(unsaved: true, creationId: UUID(), database: "lw_second"),
                inheritedJournals: [stack.restoreFile.lastPathComponent, thirdFile.lastPathComponent])
            try encode(first, to: stack.restoreFile)
            try encode(second, to: secondFile)
            XCTAssertThrowsError(try stack.archiveLocalData(id: "second"))
            XCTAssertFalse(entryIsMissing(secondFile))
            XCTAssertEqual(try decode(RestoreTransaction.self, from: stack.restoreFile).candidateInode, try stack.inode(data))
            third.candidateInode = try stack.inode(b)
            try encode(third, to: thirdFile)
            _ = try stack.archiveLocalData(id: "second")
            XCTAssertEqual(try decode(RestoreTransaction.self, from: stack.restoreFile).candidateInode, try stack.inode(data))
            _ = try stack.archiveLocalData(id: "first")
            _ = try stack.archiveLocalData(id: "third")
            XCTAssertTrue(try stack.interruptedRestores().isEmpty)
        }
    }

    func testDatabaseProbeDistinguishesConnectionFailuresFromIdentityErrors() throws {
        try withFixture { stack, settings in
            let db = Database(settings: settings, layout: stack.layout)
            for body in ["echo 'ERROR 2002 (HY000): Cannot connect' >&2; exit 1", "exec /bin/sleep 4"] {
                try executable(settings.client, body)
                XCTAssertThrowsError(try db.verifiedDatadir()) {
                    XCTAssertTrue($0.localizedDescription.contains(stack.layout.log("mariadb").path))
                    XCTAssertFalse($0.localizedDescription.contains("site resume-restore"))
                }
            }
            for body in ["echo 'ERROR 1045 (28000): Access denied' >&2; exit 1", "echo invalid", "echo /other"] {
                try executable(settings.client, body)
                XCTAssertThrowsError(try db.verifiedDatadir()) {
                    XCTAssertTrue($0.localizedDescription.contains("site resume-restore"))
                    XCTAssertTrue($0.localizedDescription.contains(coreText(body == "echo /other"
                        ? "database.running-mariadb-data-directory-does-not-match"
                        : "database.cannot-identify-running-mariadb-data-directory")))
                }
            }
            try save("{", to: stack.restoreFile)
            try executable(settings.client, #"touch "$HOME/unexpected-probe""#)
            XCTAssertThrowsError(try db.verifiedDatadir()) {
                XCTAssertTrue($0.localizedDescription.contains("site interrupted-restores"))
            }
            XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: "unexpected-probe")))
        }
    }

    func testStartRetriesRecordedServerThatIsNotAChild() throws {
        try withFixture(shortPath: true) { stack, settings in
            // The fixture records this test process. waitpid(getpid()) returns ECHILD.
            XCTAssertEqual(waitpid(getpid(), nil, WNOHANG), -1)
            XCTAssertEqual(errno, ECHILD)
            try executable(settings.client, #"""
                case "$(cat)" in
                'SELECT @@datadir;')
                    if [ ! -f "$HOME/ready" ]; then echo 'ERROR 2002 (HY000): starting' >&2; exit 1; fi
                    echo "$HOME/mariadb/" ;;
                'SELECT 1;') echo 1 ;;
                *) exit 1 ;;
                esac
                """#)
            let ready = stack.layout.root.appending(path: "ready")
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { try? save("", to: ready) }
            var started: [String] = []
            try stack.startDatabase(Database(settings: settings, layout: stack.layout), started: &started)
            XCTAssertTrue(started.isEmpty)
        }
    }

    func testDatabaseWaitRetriesOnlyUntilVerifiedOrTimedOut() throws {
        try withFixture { stack, settings in
            let db = Database(settings: settings, layout: stack.layout)
            let child = try spawn("mariadb", executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["40"],
                                  layout: stack.layout, environment: db.environment,
                                  dataDirectory: FolderIdentity(db.dataDirectory))
            defer {
                _ = signalOwned(child, SIGTERM)
                _ = waitpid(child.pid, nil, 0)
            }
            try executable(settings.client, #"""
                [ "$(cat)" = 'SELECT @@datadir;' ] || { touch "$HOME/unexpected-query"; exit 1; }
                [ -f "$HOME/accepting" ] || { echo 'ERROR 2002 (HY000): not ready' >&2; exit 1; }
                echo "$HOME/mariadb/"
                """#)
            XCTAssertThrowsError(try stack.waitForDatabase(db, child: child, timeout: 0.5)) {
                XCTAssertEqual(StoredMessage($0), StoredMessage("database.startup-timed-out", stack.layout.log("mariadb").path))
            }
            let accepting = stack.layout.root.appending(path: "accepting")
            DispatchQueue.global().asyncAfter(deadline: .now() + 9) { try? save("", to: accepting) }
            XCTAssertNoThrow(try stack.waitForDatabase(db, child: child))
            XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: "unexpected-query")))

            let wrongExecutable = ProcessIdentity(pid: child.pid, start: child.start, executable: "/usr/bin/false")
            try encode(ServiceRecord(process: wrongExecutable, transition: .starting, error: nil,
                                     dataDirectory: FolderIdentity(db.dataDirectory)), to: stack.layout.record("mariadb"))
            XCTAssertThrowsError(try stack.waitForDatabase(db, child: wrongExecutable, timeout: 1)) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("database.running-mariadb-data-directory-does-not-match")))
            }

            // A different recorded process must not be accepted even if the probe could return the right path.
            try encode(ServiceRecord(process: identity(getpid()), transition: nil, error: nil,
                                     dataDirectory: FolderIdentity(db.dataDirectory)), to: stack.layout.record("mariadb"))
            XCTAssertThrowsError(try stack.waitForDatabase(db, child: child)) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("database.running-mariadb-data-directory-does-not-match")))
            }
        }
    }

    func testDatabaseExitingDuringStartupReportsItsLogImmediately() throws {
        try withFixture(shortPath: true) { stack, settings in
            try removeIfPresent(stack.layout.record("mariadb"))
            // Exercise the server exit after a valid, unused data directory passes preflight.
            for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
                try save("fixture", to: stack.layout.data.appending(path: name))
            }
            try fs.createSymbolicLink(at: settings.maria.appending(path: "bin/mariadbd"),
                                      withDestinationURL: URL(fileURLWithPath: "/usr/bin/false"))
            var started: [String] = []
            let begin = ContinuousClock.now
            XCTAssertThrowsError(try stack.startDatabase(Database(settings: settings, layout: stack.layout),
                                                          started: &started)) {
                XCTAssertEqual(StoredMessage($0), StoredMessage("database.startup-process-exited", stack.layout.log("mariadb").path))
            }
            XCTAssertLessThan(begin.duration(to: .now), .seconds(5))
            XCTAssertEqual(started, ["mariadb"])
        }
    }

    func testNormalPathWithReplacedDirectoryCannotReuseServer() throws {
        try withFixture { stack, settings in
            let path = stack.layout.record("mariadb")
            var process = try XCTUnwrap(readRecord("mariadb", stack.layout))
            process.dataDirectory = try FolderIdentity(stack.layout.data)
            try encode(process, to: path)
            try fs.moveItem(at: stack.layout.data, to: stack.layout.backups.appending(path: "original"))
            try directory(stack.layout.data)
            XCTAssertThrowsError(try stack.createSite(id: "other", kind: .php, database: true))
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
            XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "lw_other")))
        }
    }

    func testUnswappedPredecessorReplayAfterPartialRebind() throws {
        try withFixture { stack, _ in
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(copy)
            let after = try stack.inode(stack.layout.data)
            let before = try stack.inode(copy)
            var originals: [String] = []
            var predecessors: [RestoreTransaction] = []
            for id in ["first", "second"] {
                let held = stack.layout.backups.appending(path: "restore-\(UUID())")
                try directory(held)
                let record = try RestoreTransaction(site: id, candidate: held.lastPathComponent, originalInode: before,
                    candidateInode: stack.inode(held), state: GenerationState(unsaved: true, creationId: UUID(), database: "lw_\(id)"))
                let name = ".\(held.lastPathComponent).json"
                try encode(record, to: stack.layout.state.appending(path: name))
                originals.append(name)
                predecessors.append(record)
                if id == "second" { try fs.removeItem(at: held) }
            }
            let tx = RestoreTransaction(site: "new", candidate: copy.lastPathComponent, originalInode: before,
                candidateInode: after, state: GenerationState(unsaved: true, creationId: UUID(), database: "lw_new"),
                inheritedOriginalJournals: originals)
            try encode(tx, to: stack.restoreFile)
            // Reproduce a stop after the first durable predecessor update.
            predecessors[0].originalInode = after
            try encode(predecessors[0], to: stack.layout.state.appending(path: originals[0]))
            _ = try stack.archiveLocalData(id: tx.site)
            for (record, name) in zip(predecessors, originals) {
                let rebound = try decode(RestoreTransaction.self, from: stack.layout.state.appending(path: name))
                XCTAssertEqual(rebound.originalInode, after)
                XCTAssertEqual(rebound.candidateInode, record.candidateInode)
                let site = Site(id: record.site, name: record.site, path: record.site, kind: .php,
                                database: record.state.database, php: "8.3", creationId: record.state.creationId)
                try encode([site], to: stack.settings().sites)
                try stack.resumeRestore(id: site.id)
            }
            XCTAssertTrue(try stack.interruptedRestores().isEmpty)
        }
    }

    func testCurrentDiscardedCopyAllowsOtherSiteAndArchivesOnlyJournal() throws {
        try withFixture { stack, settings in
            for id in ["a", "b"] { try stack.createSite(id: id, kind: .php, database: true) }
            let sites = try stack.readSites(settings)
            let a = try XCTUnwrap(sites.first { $0.id == "a" })
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            try directory(copy)
            let tx = try RestoreTransaction(site: a.id, candidate: copy.lastPathComponent,
                originalInode: stack.inode(stack.layout.data), candidateInode: stack.inode(copy),
                state: GenerationState(unsaved: true, creationId: a.creationId, database: a.database))
            try encode(tx, to: stack.restoreFile)
            let journal = try Data(contentsOf: stack.restoreFile)
            try fs.removeItem(at: copy)
            try encode(sites.filter { $0.id != a.id }, to: settings.sites)
            let store = GenerationStore(site: a, settings: settings, layout: stack.layout)
            let kept = [store.stateFile, siteConfig(a.id, layout: stack.layout), stack.layout.account,
                        stack.layout.data.appending(path: "lw_a")]
            let bytes = try kept.map { try Data(contentsOf: $0) }
            XCTAssertEqual(try stack.syncStatus(site: "b").count, 1)
            let processFile = stack.layout.record("mariadb")
            let originalProcess = try Data(contentsOf: processFile)
            var unknown = try decode(ServiceRecord.self, from: processFile)
            unknown.dataDirectory = nil
            try encode(unknown, to: processFile)
            XCTAssertThrowsError(try stack.localArchivePlan(id: a.id))
            try originalProcess.write(to: processFile, options: .atomic)
            let plan = try stack.localArchivePlan(id: a.id, remember: true)
            XCTAssertTrue(plan.preservesLocalData)
            try fs.createSymbolicLink(atPath: copy.path, withDestinationPath: copy.path + "-missing")
            XCTAssertThrowsError(try stack.archiveLocalData(id: a.id, confirmedPlan: plan))
            try fs.removeItem(at: copy)
            let backup = try stack.archiveLocalData(id: a.id, confirmedPlan: plan)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: backup.path), [stack.restoreFile.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: backup.appending(path: stack.restoreFile.lastPathComponent)), journal)
            XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, bytes)
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
        }
    }

    func testLegacyDiscardedUnswappedCopyArchivesOnlyJournal() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "demo", kind: .php, database: true)
            let site = try XCTUnwrap(stack.readSites(settings).first)
            let copy = stack.layout.backups.appending(path: "restore-\(UUID())")
            let normal = try stack.inode(stack.layout.data)
            let tx = RestoreTransaction(site: site.id, candidate: copy.lastPathComponent, originalInode: normal,
                                        candidateInode: normal + 1, state: GenerationState(unsaved: true))
            try encode(tx, to: stack.restoreFile)
            let original = try Data(contentsOf: stack.restoreFile)
            let plan = try stack.localArchivePlan(id: site.id, remember: true)
            XCTAssertTrue(plan.preservesLocalData)
            try fs.createSymbolicLink(atPath: copy.path, withDestinationPath: copy.path + "-missing")
            XCTAssertThrowsError(try stack.archiveLocalData(id: site.id, confirmedPlan: plan))
            try fs.removeItem(at: copy)
            let changed = RestoreTransaction(site: site.id, candidate: tx.candidate, originalInode: normal + 2,
                                            candidateInode: tx.candidateInode, state: tx.state)
            try encode(changed, to: stack.restoreFile)
            XCTAssertThrowsError(try stack.localArchivePlan(id: site.id))
            try original.write(to: stack.restoreFile)
            let backup = try stack.archiveLocalData(id: site.id, confirmedPlan: plan)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: backup.path), [stack.restoreFile.lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: backup.appending(path: stack.restoreFile.lastPathComponent)), original)
            XCTAssertTrue(entryIsMissing(stack.restoreFile))
            XCTAssertEqual(try stack.inode(stack.layout.data), normal)
            XCTAssertFalse(entryIsMissing(siteConfig(site.id, layout: stack.layout)))
            XCTAssertEqual(try stack.readSites(settings), [site])
        }
    }

    func testLegacyUnsavedRestoreArchiveAndVerifiedAdoption() throws {
        for adopt in [false, true] {
            try withFixture { stack, settings in
                try stack.createSite(id: "demo", kind: .php, database: true)
                let site = Site(id: "demo", name: "demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
                let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
                try encode([site], to: settings.sites)
                try removeIfPresent(store.stateFile)
                let old = stack.layout.backups.appending(path: "restore-\(UUID())")
                try directory(old)
                let journal = try RestoreTransaction(site: site.id, candidate: old.lastPathComponent,
                    originalInode: stack.inode(old), candidateInode: stack.inode(stack.layout.data),
                    state: GenerationState(unsaved: true))
                try encode(journal, to: stack.restoreFile)
                let bytes = try Data(contentsOf: stack.restoreFile)
                let connection = siteConfig(site.id, layout: stack.layout)
                let config = try Data(contentsOf: connection)
                try removeIfPresent(connection)
                XCTAssertThrowsError(try stack.localAdoptionPlan(id: site.id))
                if adopt {
                    try config.write(to: connection)
                    let plan = try stack.localAdoptionPlan(id: site.id)
                    let marker = stack.layout.data.appending(path: "lw_demo")
                    try removeIfPresent(marker)
                    XCTAssertThrowsError(try stack.adoptLocalData(id: site.id, planToken: XCTUnwrap(plan.token)))
                    try save("", to: marker)
                    let verified = try stack.localAdoptionPlan(id: site.id)
                    try stack.adoptLocalData(id: site.id, planToken: XCTUnwrap(verified.token))
                    XCTAssertTrue(try store.state().unsaved)
                    XCTAssertNotNil(try store.state().creationId)
                } else {
                    let plan = try stack.localArchivePlan(id: site.id, remember: true)
                    XCTAssertNil(plan.database)
                    let backup = try stack.archiveLocalData(id: site.id, confirmedPlan: plan)
                    XCTAssertEqual(try Data(contentsOf: backup.appending(path: ".restore.json")), bytes)
                    XCTAssertFalse(entryIsMissing(stack.layout.data.appending(path: "lw_demo")))
                }
                XCTAssertTrue(entryIsMissing(stack.restoreFile))
                XCTAssertEqual(try stack.inode(old), journal.originalInode)
                XCTAssertEqual(try stack.inode(stack.layout.data), journal.candidateInode)
            }
        }
    }

    func testLegacyPlacedDumpNeedsMatchingBytesAndExplicitAdoption() throws {
        try withFixture { stack, settings in
            let site = Site(id: "demo", name: "demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
            try encode([site], to: settings.sites)
            let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
            try directory(store.folder)
            let id = UUID().uuidString.lowercased()
            try save("draft", to: store.staged(id))
            let digest = try fileDigest(store.staged(id))
            let draft = Generation(site: site.id, database: "lw_demo", id: id, parent: nil, sha256: digest.sha256,
                size: digest.size, createdAt: Date(), host: "", product: "MariaDB", version: "11", appVersion: "0.7.0", complete: true)
            try encode(GenerationState(unsaved: true, pending: draft), to: store.stateFile)
            try save("other", to: store.archive(id))
            XCTAssertThrowsError(try stack.localAdoptionPlan(id: site.id))
            try save("draft", to: store.archive(id))
            let unrelated = store.folder.appending(path: "other.sql.gz")
            try save("other", to: unrelated)
            XCTAssertThrowsError(try stack.localAdoptionPlan(id: site.id))
            try removeIfPresent(unrelated)
            XCTAssertThrowsError(try store.checkOwnership { true })
            let legacy = try XCTUnwrap(stack.dashboard()?.sites.first)
            XCTAssertTrue(legacy.canAdoptLocalData)
            XCTAssertTrue(legacy.canArchiveLocalData)
            let plan = try stack.localAdoptionPlan(id: site.id)
            try stack.adoptLocalData(id: site.id, planToken: XCTUnwrap(plan.token))
            try removeIfPresent(stack.layout.record("mariadb"))
            _ = try stack.save(site: site.id)
            XCTAssertEqual(try store.state().generation, id)
            let manifest = try decode(Generation.self, from: store.folder.appending(path: "\(id).json"))
            XCTAssertEqual(manifest.creationId, try store.state().creationId)
            XCTAssertEqual(manifest.sha256, digest.sha256)
        }
    }

    func testDryRunBindsExactLegacyRegistrationWithoutWritingIt() throws {
        for operation in ["delete", "archive-local", "adopt-local"] {
            try withFixture { stack, settings in
                let site = Site(id: "demo", name: "demo", path: "demo", kind: .php, database: "lw_demo", php: "8.3")
                try encode([site], to: settings.sites)
                if operation != "delete" {
                    try encode(GenerationState(unsaved: true), to: stack.layout.state.appending(path: "demo.json"))
                }
                func plan() throws -> UUID {
                    switch operation {
                    case "delete": return try XCTUnwrap(stack.siteDeletionPlan(id: site.id, remember: true).token)
                    case "archive-local": return try XCTUnwrap(stack.localArchivePlan(id: site.id, remember: true).token)
                    default: return try XCTUnwrap(stack.localAdoptionPlan(id: site.id).token)
                    }
                }
                func execute(_ token: UUID) throws {
                    switch operation {
                    case "delete": _ = try stack.deleteSite(id: site.id, deleteFolder: false, planToken: token)
                    case "archive-local": _ = try stack.archiveLocalData(id: site.id, planToken: token)
                    default: try stack.adoptLocalData(id: site.id, planToken: token)
                    }
                }
                let original = try Data(contentsOf: settings.sites)
                let token = try plan()
                XCTAssertEqual(try Data(contentsOf: settings.sites), original, operation)
                var rows = try registrations(settings)
                rows[0]["future"] = 2
                try writeRegistrations(rows, settings)
                let changed = try Data(contentsOf: settings.sites)
                XCTAssertThrowsError(try execute(token))
                XCTAssertEqual(try Data(contentsOf: settings.sites), changed)
                try execute(plan())
                if operation != "delete" { XCTAssertNotNil(try stack.readSites(settings).first?.creationId) }
            }
        }
    }

    #if DEBUG
    func testReplacementGenerationsStayAfterOldDeletionCompletes() throws {
        for mixed in [false, true] {
            try withFixture { stack, settings in
                try stack.createSite(id: "demo", kind: .php, database: true)
                var site = try XCTUnwrap(stack.readSites(settings).first)
                var interrupted = stack
                interrupted.deletionCheckpoint = { if $0 == "before-cleanup" { throw DeletionInterruption() } }
                XCTAssertThrowsError(try interrupted.deleteSite(id: site.id))
                let oldID = site.creationId
                site.creationId = UUID()
                try encode([site], to: settings.sites)
                let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
                try directory(store.folder)
                let id = UUID().uuidString
                try save("replacement", to: store.archive(id))
                let digest = try fileDigest(store.archive(id))
                let manifest = Generation(site: site.id, database: "lw_demo", id: id, parent: nil, sha256: digest.sha256,
                    size: digest.size, createdAt: Date(), host: "", product: "MariaDB", version: "11", appVersion: "", complete: true,
                    creationId: site.creationId)
                try encode(manifest, to: store.folder.appending(path: "\(id).json"))
                let oldGeneration = UUID().uuidString
                if mixed {
                    try save("replacement", to: store.archive(oldGeneration))
                    let old = Generation(site: site.id, database: "lw_demo", id: oldGeneration, parent: nil,
                        sha256: digest.sha256, size: digest.size, createdAt: Date(), host: "", product: "MariaDB",
                        version: "11", appVersion: "", complete: true, creationId: oldID)
                    try encode(old, to: store.folder.appending(path: "\(oldGeneration).json"))
                }
                let archive = try XCTUnwrap(stack.deletionRecords().first).archive
                try stack.resumeDeletion(id: site.id)
                if mixed {
                    XCTAssertTrue(entryIsMissing(store.archive(oldGeneration)))
                    XCTAssertEqual(try fileDigest(archive.appending(path: "\(oldGeneration).sql.gz")).sha256, digest.sha256)
                }
                XCTAssertEqual(try store.verified(id).creationId, site.creationId)
                XCTAssertTrue(try stack.interruptedDeletions().isEmpty)
                XCTAssertNoThrow(try stack.requireNoDeletion(site))
            }
        }
    }
    #endif

    private func withFixture(shortPath: Bool = false, _ test: (LocalStack, Settings) throws -> Void) throws {
        let root = shortPath ? try makeServiceTestDirectory() : canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        var stack = LocalStack(home: root.appending(path: "local"))
        // This fixture represents schemas by files and the server by the XCTest process.
        // Model revocation in that same database. Real socket and grant checks run in verify-db-admin.
        stack.revokeNewSchemaGrants = { db, schema in
            try removeIfPresent(db.layout.data.appending(path: schema + "-admin-grant"))
        }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 28080, healthPort: 28079)
        for folder in [stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data,
                       stack.layout.state, stack.layout.staging, stack.layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try directory(stack.layout.data.appending(path: "mysql"))
        try encode(settings, to: stack.layout.settings)
        try encode([Site](), to: settings.sites)
        try encode(Accounts(admin: randomSecret(), monitor: randomSecret(), sites: [:]), to: stack.layout.account)
        try encode(ServiceRecord(process: try XCTUnwrap(identity(getpid())), transition: nil, error: nil,
                                 dataDirectory: FolderIdentity(stack.layout.data)),
                   to: stack.layout.record("mariadb"))
        let php = settings.formula("php@8.3")
        try executable(php.appending(path: "sbin/php-fpm"), "printf 'PHP 8.3.99 (fpm-fcgi)\\n'")
        try executable(php.appending(path: "bin/php"), #"""
            if [ "$1" = -n ] && [ "$2" = -l ]; then [ -f "$3" ]; exit; fi
            if [ "$1" = -n ]; then printf '8.3.99'; exit; fi
            [ "$1" = -d ] && [ "$2" = display_errors=stderr ] || exit 1
            shift 2
            exec "$@"
            """#)
        try executable(settings.brewPrefix.appending(path: "bin/wp"), #"""
            folder="$(printf '%s' "$1" | cut -c8-)"
            [ "$2" = --skip-packages ] || exit 1
            shift 2
            printf '%s %s\n' "$1" "$2" >> "$HOME/wp-steps"
            case "$1 $2" in
              'core download')
                [ "$3" = --locale=ja ] || exit 1
                touch "$folder/index.php"
                if [ -f "$HOME/fail-download" ]; then echo 'Error: cURL error 6'; exit 1; fi
                ;;
              'config create')
                [ "$3" = "--config-file=$folder/wp-config.php" ] && [ "$4" = --skip-check ] &&
                  [ "$5" = --skip-salts ] && [ "$6" = --extra-php ] &&
                  [ "$8" = --dbname=placeholder ] && [ "$9" = --dbuser=placeholder ] || exit 1
                [ -f "$LOCALREDMINE_SITE_CONFIG" ] || exit 1
                cat > "$folder/wp-config.php" <<'PHP'
            <?php
            define( 'DB_NAME', '' );
            define( 'DB_USER', '' );
            define( 'DB_PASSWORD', '' );
            define( 'DB_HOST', 'localhost' );
            PHP
                cat >> "$folder/wp-config.php"
                ;;
              'core install')
                [ "$3" = '--url=http://localhost:28080/blog' ] ||
                  [ "$3" = '--url=http://localhost:28080/created/blog' ] ||
                  [ "$3" = '--url=http://localhost:28080/existing' ] || exit 1
                [ "$4" = --title=blog ] && [ "$5" = --admin_user=admin ] &&
                  [ "$6" = --admin_email=admin@example.com ] && [ "$7" = --locale=ja ] &&
                  [ "$8" = --skip-email ] && [ "$9" = --prompt=admin_password ] && [ "$#" = 9 ] || exit 1
                IFS= read -r password
                [ -n "$password" ] || exit 1
                if [ -f "$HOME/fail-wp" ]; then printf '%s\n' "$password" >&2; exit 1; fi
                ;;
              'option update')
                [ "$3" = siteurl ] || [ "$3" = home ] || exit 1
                [ "$4" = 'http://localhost:28080/blog' ] || exit 1
                ;;
              *) exit 1 ;;
            esac
            """#)
        try executable(settings.client, #"""
            sql="$(cat)"
            schema="$(printf '%s\n' "$sql" | sed -n "s/.*SCHEMA_NAME = '\([^']*\)'.*/\1/p" | head -1)"
            case "$sql" in
              'SELECT 1;') printf '1\n' ;;
              'SELECT @@datadir;') echo "$HOME/mariadb/" ;;
              "CREATE USER IF NOT EXISTS 'lw_admin'"*) exit 0 ;;
              *'SELECT (SELECT COUNT(*)'*)
                if [ -f "$HOME/mariadb/$schema" ] || [ -f "$HOME/mariadb/$schema-user" ]; then
                  printf '1\n'; else printf '0\n'; fi ;;
              'SELECT COUNT(*) FROM mysql.user '*)
                user="$(printf '%s' "$sql" | cut -d"'" -f2)"
                if [ -f "$HOME/mariadb/$user-user" ]; then echo 1; else echo 0; fi ;;
              'SHOW CREATE USER '*) echo "CREATE USER 'lw_demo'@'localhost'" ;;
              'SHOW GRANTS '*) echo "GRANT USAGE ON *.* TO 'lw_demo'@'localhost'" ;;
              'DROP USER IF EXISTS '*)
                [ ! -f "$HOME/fail-drop-user" ] || exit 1
                user="$(printf '%s' "$sql" | cut -d"'" -f2)"
                rm -f "$HOME/mariadb/$user-user"
                [ ! -f "$HOME/lost-drop-reply" ] ;;
              "CREATE USER 'lw_demo'"*) touch "$HOME/mariadb/lw_demo-user" ;;
              '-- Dump completed')
                [ ! -f "$HOME/fail-restore" ] && touch "$HOME/mariadb/lw_demo" ;;
              *'FROM information_schema.SCHEMATA'*)
                if [ -f "$HOME/mariadb/$schema" ]; then printf '1\n'; else printf '0\n'; fi ;;
              *'FROM information_schema.VIEWS'*) exit 0 ;;
              *'FROM information_schema.TABLES'*) printf '0\n' ;;
              'CREATE DATABASE IF NOT EXISTS '*)
                schema="$(printf '%s\n' "$sql" | sed -n 's/^CREATE DATABASE IF NOT EXISTS .\([a-z0-9_-]*\).;$/\1/p')"
                [ -n "$schema" ] && touch "$HOME/mariadb/$schema" "$HOME/mariadb/$schema-user" ;;
              'DROP DATABASE IF EXISTS '*)
                schema="$(printf '%s\n' "$sql" | sed -n 's/^DROP DATABASE IF EXISTS .\([a-z0-9_-]*\).;.*/\1/p')"
                [ -n "$schema" ] && rm -f "$HOME/mariadb/$schema" ;;
              *) exit 1 ;;
            esac
            """#)
        try executable(settings.maria.appending(path: "bin/mariadb-dump"), "printf '%s\\n' '-- Dump completed'")
        try test(stack, settings)
    }

    private func executable(_ url: URL, _ body: String) throws {
        try directory(url.deletingLastPathComponent())
        try save("#!/bin/sh\n" + body + "\n", to: url)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
    }

    private func registrations(_ settings: Settings) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings.sites)) as? [[String: Any]])
    }

    private func writeRegistrations(_ rows: [[String: Any]], _ settings: Settings) throws {
        try JSONSerialization.data(withJSONObject: rows).write(to: settings.sites, options: .atomic)
    }
}
