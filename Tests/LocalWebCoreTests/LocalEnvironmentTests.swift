import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class LocalEnvironmentTests: XCTestCase {
    private struct Fixture {
        let base: URL
        var original: URL { base.appending(path: "old") }
        var target: URL { base.appending(path: "new") }
        var shared: URL { base.appending(path: "shared") }
        var file: URL { base.appending(path: "prefs/environment.json") }

        func preferences(environment: [String: String] = [:]) -> LocalEnvironmentPreferences {
            LocalEnvironmentPreferences(file: file, defaultHome: original, environment: environment)
        }

        func configure(_ root: URL, shared: URL) throws {
            let layout = Layout(root: root)
            for folder in [layout.config, layout.data, layout.run, layout.logs, layout.state, layout.staging, layout.backups] {
                try directory(folder)
            }
            try encode(Settings(sharedRoot: shared, brewPrefix: URL(fileURLWithPath: "/opt/homebrew"),
                                sitePort: 28580, healthPort: 28579), to: layout.settings)
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let template = strdup("/private/tmp/lws-pref.XXXXXX")!
        defer { free(template) }
        let path = try XCTUnwrap(mkdtemp(template))
        let base = canonical(URL(fileURLWithPath: String(cString: path), isDirectory: true))
        let fixture = Fixture(base: base)
        defer { try? fs.removeItem(at: fixture.base) }
        try directory(fixture.original)
        try directory(fixture.target)
        try body(fixture)
    }

    func testResolutionAndPersistence() throws {
        try withFixture { f in
            XCTAssertEqual(f.preferences().resolve().current.path, f.original.path)
            XCTAssertTrue(entryIsMissing(f.file))
            let pending = try f.preferences().schedule(f.target, from: f.original)
            XCTAssertEqual(f.preferences().resolve().current.path, f.original.path)
            XCTAssertEqual(f.preferences().resolve().pending?.path, f.target.path)
            XCTAssertEqual(f.preferences().prepareForLaunch().current.path, f.target.path)
            XCTAssertEqual(f.preferences().resolve().current.path, f.target.path)
            XCTAssertNil(f.preferences().resolve().pending)

            let override = f.preferences(environment: ["LOCALREDMINE_HOME": f.original.path])
            XCTAssertEqual(override.resolve().current.path, f.original.path)
            XCTAssertTrue(override.prepareForLaunch().usesEnvironmentVariable)
            XCTAssertEqual(override.resolve(explicitHome: f.target).current.path, f.target.path)
            XCTAssertThrowsError(try override.schedule(f.target, from: f.original))
            XCTAssertThrowsError(try override.cancel(pending, from: f.original))
            XCTAssertEqual(f.preferences().resolve().current.path, f.target.path)
        }
    }

    func testInvalidPreferencesWarnAndFallBack() throws {
        try withFixture { f in
            try directory(f.file.deletingLastPathComponent())
            for text in ["{", #"{"active":"https://example.invalid/"}"#] {
                try save(text, to: f.file)
                for language in ["en", "ja"] {
                    Localization.$languageOverride.withValue(language) {
                        let selection = f.preferences().resolve()
                        XCTAssertEqual(selection.current.path, f.original.path)
                        XCTAssertTrue(selection.warning?.contains("~/Documents/LocalRedmine") == true)
                    }
                }
                XCTAssertNil(f.preferences(environment: ["LOCALREDMINE_HOME": f.target.path]).resolve().warning)
                XCTAssertThrowsError(try f.preferences().schedule(f.target, from: f.original))
                XCTAssertEqual(try String(contentsOf: f.file, encoding: .utf8), text)
            }
            let alias = f.base.appending(path: "unreadable-settings")
            try fs.createSymbolicLink(at: alias, withDestinationURL: f.file)
            let other = LocalEnvironmentPreferences(file: alias, defaultHome: f.original)
            XCTAssertNotNil(other.resolve().warning)
            XCTAssertEqual(other.resolve().current.path, f.original.path)
        }
    }

    func testValidationRejectsUnsuitableDirectoriesWithoutReplacingPendingChoice() throws {
        try withFixture { f in
            try f.configure(f.original, shared: f.shared)
            try directory(f.shared.appending(path: "inside"))
            try f.preferences().schedule(f.target, from: f.original)
            let saved = try Data(contentsOf: f.file)
            let regular = f.base.appending(path: "file")
            try save("", to: regular)
            let nonempty = f.base.appending(path: "nonempty")
            try directory(nonempty)
            try save("", to: nonempty.appending(path: "other"))
            let unwritable = f.base.appending(path: "read-only")
            try directory(unwritable)
            XCTAssertEqual(chmod(unwritable.path, 0o500), 0)
            defer { chmod(unwritable.path, 0o700) }
            let long = f.base.appending(path: String(repeating: "界", count: 30))
            let unsupported = f.base.appending(path: "invalid|name")
            let alias = f.base.appending(path: "alias")
            try fs.createSymbolicLink(at: alias, withDestinationURL: f.original)
            try directory(long)
            try directory(unsupported)
            let candidates = [regular, nonempty, unwritable, long, unsupported, f.original, alias,
                              f.base.appending(path: "missing"), f.shared, f.shared.appending(path: "inside")]
            for candidate in candidates {
                XCTAssertThrowsError(try f.preferences().schedule(candidate, from: f.original), candidate.path)
                XCTAssertEqual(try Data(contentsOf: f.file), saved)
            }

            let parentOfShared = f.base.appending(path: "shares")
            let childShared = parentOfShared.appending(path: "data")
            try directory(childShared)
            try f.configure(f.original, shared: childShared)
            XCTAssertThrowsError(try f.preferences().schedule(parentOfShared, from: f.original)) {
                XCTAssertEqual($0.localizedDescription, coreText("stack.use-separate-directories-local-root-data-folder"))
            }
        }
    }

    func testExistingEnvironmentsRetainTheirOwnDataAndSettings() throws {
        try withFixture { f in
            let oldLayout = Layout(root: f.original)
            let newLayout = Layout(root: f.target)
            try f.configure(f.original, shared: f.shared)
            let otherShare = f.base.appending(path: "another-share")
            try f.configure(f.target, shared: otherShare)
            let database = oldLayout.data.appending(path: "fixture")
            try save("original", to: database)
            let files = [oldLayout.settings, newLayout.settings, database]
            let before = try files.map { try Data(contentsOf: $0) }

            try f.preferences().schedule(f.target, from: f.original)
            XCTAssertEqual(f.preferences().prepareForLaunch().current.path, f.target.path)
            try f.preferences().schedule(f.original, from: f.target)
            XCTAssertEqual(f.preferences().prepareForLaunch().current.path, f.original.path)
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: newLayout.data.path), [])
        }
    }

    func testPromotionRevalidatesTargetAndChecksEveryOwnedService() throws {
        try withFixture { f in
            try f.configure(f.original, shared: f.shared)
            let layout = Layout(root: f.original)
            try f.preferences().schedule(f.target, from: f.original)
            let before = try Data(contentsOf: f.file)
            let process = try XCTUnwrap(identity(getpid()))
            for service in ["apache", "mariadb", "dbsave", "php-fpm-8.6"] {
                let record = layout.record(service)
                try encode(ServiceRecord(process: process, transition: nil, error: nil), to: record)
                let selection = f.preferences().prepareForLaunch()
                XCTAssertEqual(selection.current.path, f.original.path)
                XCTAssertEqual(selection.pending?.path, f.target.path)
                XCTAssertTrue(selection.warning?.contains(coreText("environment.services-running")) == true)
                XCTAssertEqual(try Data(contentsOf: f.file), before)
                try fs.removeItem(at: record)
            }
            try LocalStack(home: f.original).locked {
                XCTAssertNotNil(f.preferences().prepareForLaunch().warning)
            }
            let badRecord = layout.record("mariadb")
            try save("{", to: badRecord)
            XCTAssertTrue(f.preferences().prepareForLaunch().warning?.contains(coreText("environment.cannot-check-services")) == true)
            try fs.removeItem(at: badRecord)

            let added = f.target.appending(path: "unrelated")
            try save("", to: added)
            XCTAssertNotNil(f.preferences().prepareForLaunch().warning)
            XCTAssertEqual(try Data(contentsOf: f.file), before)
            try fs.removeItem(at: added)
            try save("", to: f.target.appending(path: ".DS_Store"))
            XCTAssertEqual(f.preferences().prepareForLaunch().current.path, f.target.path)
        }
    }

    func testCancellationAndFailedWritesKeepEnvironmentDataAndCommittedChoice() throws {
        try withFixture { f in
            let store = f.preferences()
            let pending = try store.schedule(f.target, from: f.original)
            _ = try store.cancel(pending, from: f.original)
            XCTAssertEqual(store.prepareForLaunch().current.path, f.original.path)
            XCTAssertNil(store.resolve().pending)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: f.target.path), [])

            let next = try store.schedule(f.target, from: f.original)
            let another = f.base.appending(path: "another")
            try directory(another)
            let bytes = try Data(contentsOf: f.file)
            let parent = f.file.deletingLastPathComponent()
            XCTAssertEqual(chmod(parent.path, 0o500), 0)
            defer { chmod(parent.path, 0o700) }
            XCTAssertThrowsError(try store.schedule(another, from: f.original))
            XCTAssertThrowsError(try store.cancel(next, from: f.original))
            XCTAssertNotNil(store.prepareForLaunch().warning)
            XCTAssertEqual(try Data(contentsOf: f.file), bytes)
            XCTAssertEqual(store.resolve().current.path, f.original.path)
            XCTAssertEqual(store.resolve().pending?.path, f.target.path)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: f.original.path), [])
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: f.target.path), [])
        }
    }

    func testInitializedEnvironmentWithoutRunDefersSwitch() throws {
        try withFixture { f in
            try f.configure(f.original, shared: f.shared)
            let stack = LocalStack(home: f.original)
            try stack.locked {}
            let store = f.preferences()
            try store.schedule(f.target, from: f.original)
            try fs.moveItem(at: stack.layout.run, to: f.base.appending(path: "run-away"))
            let before = try Data(contentsOf: f.file)

            let launch = store.prepareForLaunch()
            XCTAssertEqual(launch.current.path, f.original.path)
            XCTAssertEqual(launch.pending?.path, f.target.path)
            XCTAssertTrue(launch.warning?.contains(coreText("environment.cannot-check-services")) == true)
            XCTAssertEqual(try Data(contentsOf: f.file), before)
        }
    }

    func testProcessLookupFailureDefersSwitchButMissingAndReusedPIDsAllowIt() throws {
        try withFixture { f in
            try f.configure(f.original, shared: f.shared)
            let record = Layout(root: f.original).record("apache")
            let process = try XCTUnwrap(identity(getpid()))
            try encode(ServiceRecord(process: process), to: record)
            let store = f.preferences()
            try store.schedule(f.target, from: f.original)

            let launch = store.prepareForLaunch { recorded in
                XCTAssertEqual(recorded, process)
                return .unknown
            }
            XCTAssertEqual(launch.current.path, f.original.path)
            XCTAssertEqual(launch.pending?.path, f.target.path)
            XCTAssertTrue(launch.warning?.contains(coreText("environment.cannot-check-services")) == true)

            let missing = ProcessIdentity(pid: Int32.max, start: process.start, executable: process.executable)
            let reused = ProcessIdentity(pid: process.pid, start: process.start - 1, executable: process.executable)
            let differentExecutable = ProcessIdentity(pid: process.pid, start: process.start, executable: "/different")
            try encode(ServiceRecord(process: missing), to: record)
            try encode(ServiceRecord(process: reused), to: Layout(root: f.original).record("mariadb"))
            try encode(ServiceRecord(process: differentExecutable), to: Layout(root: f.original).record("php-fpm-8.6"))
            XCTAssertEqual(store.prepareForLaunch().current.path, f.target.path)
        }
    }

    func testReplacementEnvironmentCannotBePromotedAndCanBeReselected() throws {
        try withFixture { f in
            let store = f.preferences()
            let pending = try store.schedule(f.target, from: f.original)
            try fs.moveItem(at: f.target, to: f.base.appending(path: "original-target"))
            try f.configure(f.target, shared: f.shared)
            let before = try Data(contentsOf: f.file)

            let launch = store.prepareForLaunch()
            XCTAssertEqual(launch.current.path, f.original.path)
            XCTAssertEqual(launch.pending?.path, f.target.path)
            XCTAssertTrue(launch.warning?.contains(coreText("environment.pending-folder-changed", f.target.path)) == true)
            XCTAssertEqual(try Data(contentsOf: f.file), before)

            guard case .cancelled = try store.cancel(pending, from: f.original) else {
                return XCTFail("Expected the unchanged reservation to be cancelled")
            }
            try store.schedule(f.target, from: f.original)
            XCTAssertEqual(store.prepareForLaunch().current.path, f.target.path)
        }
    }

    func testLegacyPendingChoiceIsRevalidatedAndUsesSameURLFormatOnPromotion() throws {
        try withFixture { f in
            try directory(f.file.deletingLastPathComponent())
            let legacy = URL(fileURLWithPath: f.target.path, isDirectory: false)
            try encode(["pending": legacy], to: f.file)
            let unrelated = f.target.appending(path: "unrelated")
            try save("", to: unrelated)
            let store = f.preferences()
            XCTAssertNotNil(store.prepareForLaunch().warning)
            try fs.removeItem(at: unrelated)
            XCTAssertEqual(store.prepareForLaunch().current.path, f.target.path)
            let active = try decode([String: URL].self, from: f.file)["active"]
            try store.schedule(f.original, from: f.target)
            let pending = try XCTUnwrap(store.resolve().pending)
            XCTAssertEqual(active?.absoluteString.hasSuffix("/"), pending.absoluteString.hasSuffix("/"))
        }
    }

    func testStaleCancellationRefreshesPendingAndIgnoresTrailingSlash() throws {
        try withFixture { f in
            let store = f.preferences()
            let first = try store.schedule(f.target, from: f.original)
            let other = f.base.appending(path: "other")
            try directory(other)
            try store.schedule(other, from: f.original)
            let before = try Data(contentsOf: f.file)
            guard case .changed(let latest) = try store.cancel(first, from: f.original) else {
                return XCTFail("Expected the new reservation to be retained")
            }
            XCTAssertEqual(latest?.folder.path, other.path)
            XCTAssertEqual(try Data(contentsOf: f.file), before)

            try encode(["pending": URL(fileURLWithPath: other.path, isDirectory: false)], to: f.file)
            guard case .cancelled = try store.cancel(XCTUnwrap(latest), from: f.original) else {
                return XCTFail("Expected both URL spellings to match")
            }
            XCTAssertNil(store.resolve().pending)
        }
    }

    func testSavedActiveFileWarnsButMissingDirectoryIsKept() throws {
        try withFixture { f in
            let active = f.base.appending(path: "active")
            try directory(f.file.deletingLastPathComponent())
            try encode(["active": active], to: f.file)
            let store = f.preferences()
            XCTAssertEqual(store.resolve().current.path, active.path)
            XCTAssertNil(store.resolve().warning)
            try save("", to: active)
            for selection in [store.resolve(), store.prepareForLaunch()] {
                XCTAssertEqual(selection.current.path, f.original.path)
                XCTAssertTrue(selection.warning?.contains(coreText("environment.invalid-active-folder", active.path)) == true)
            }
        }
    }
}
