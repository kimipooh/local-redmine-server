import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class MAMPServerVersionTests: XCTestCase {
    func testServerVersionAndSelectedSeries() throws {
        for (banner, version, series) in [
            ("/Applications/MAMP/Library/bin/mysql80/bin/mysqld  Ver 8.0.46 for macos on arm64", "8.0.46", "80"),
            ("mysqld  Ver 9.1.1 for macos on arm64 (MySQL Community Server - GPL)", "9.1.1", "91"),
            ("mysqld  Ver 5.7.44 for osx on x86_64", "5.7.44", "57"),
        ] {
            XCTAssertEqual(mampServerVersion(banner), version)
            XCTAssertTrue(mampSeriesMatches(series, version: version))
        }
        XCTAssertFalse(mampSeriesMatches("80", version: "9.1.1"))
        XCTAssertFalse(mampSeriesMatches("80", version: "8..0.46"))
        for output in ["", "mysql  Ver 8.0.46", "mysqld  Ver 8.0", "mysqld  Ver 10.11.6-MariaDB",
                       "mysqld  Ver 8.0.46\nmysqld  Ver 9.1.1"] {
            XCTAssertNil(mampServerVersion(output), output)
        }
    }

    func testBundledServerProbeAndComponentValidation() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let mamp = MAMPInstallation(root: root, series: "91")
        try directory(mamp.server.deletingLastPathComponent())
        try directory(mamp.data)

        func script(_ url: URL, _ body: String) throws {
            try save("#!/bin/sh\n" + body + "\n", to: url)
            XCTAssertEqual(chmod(url.path, 0o700), 0)
        }

        XCTAssertThrowsError(try mamp.detectServerVersion()) { error in
            XCTAssertEqual((error as? MAMPImportFailure)?.kind, .other)
        }
        try script(mamp.server, """
            test "$#" = 2 && test "$1" = '--no-defaults' && test "$2" = '--version' || exit 3
            printf '%s\\n' 'mysqld  Ver 9.1.1 for macos'
            """)
        let version = try mamp.detectServerVersion()
        XCTAssertEqual(version, "9.1.1")
        for name in ["mysql", "mysqldump"] {
            try script(mamp.server.deletingLastPathComponent().appending(path: name), "exit 99")
        }
        try mamp.verifyComponents(version: version)

        XCTAssertThrowsError(try mamp.verifyComponents(version: "8.0.46")) { error in
            let failure = error as? MAMPImportFailure
            XCTAssertEqual(failure?.kind, .compatibility)
            XCTAssertEqual(failure?.version, "8.0.46")
        }
        let dump = mamp.server.deletingLastPathComponent().appending(path: "mysqldump")
        XCTAssertEqual(chmod(dump.path, 0o600), 0)
        XCTAssertThrowsError(try mamp.verifyComponents(version: version))
        XCTAssertEqual(chmod(dump.path, 0o700), 0)
        try fs.removeItem(at: mamp.data)
        try save("not a directory", to: mamp.data)
        XCTAssertThrowsError(try mamp.verifyComponents(version: version))
        try script(mamp.server, "echo 'mysql  Ver 9.1.1'")
        XCTAssertThrowsError(try mamp.detectServerVersion()) { error in
            XCTAssertEqual((error as? MAMPImportFailure)?.kind, .versionUnavailable)
        }
        try script(mamp.server, "echo 'mysqld  Ver 9.1.1'; exit 1")
        XCTAssertThrowsError(try mamp.detectServerVersion()) { error in
            XCTAssertEqual((error as? MAMPImportFailure)?.kind, .versionUnavailable)
        }
    }

    func testFailureClassificationAndBilingualWarning() {
        XCTAssertTrue(mampCompatibilityFailure("[ERROR] Invalid MySQL server upgrade: from 80040 to 90101"))
        XCTAssertTrue(mampCompatibilityFailure("mysqldump: [ERROR] unknown variable 'column-statistics=0'."))
        for note in ["permission denied", "No space left on device", "timed out", "InnoDB initialization aborted"] {
            XCTAssertFalse(mampCompatibilityFailure(note))
        }

        let compatibility = MAMPImportFailure(kind: .compatibility, stage: .startup, version: "9.1.1",
                                              reason: StoredMessage("mampMigration.cannot-start-mysql-copy-see-mysql-log"))
        let unavailable = MAMPImportFailure(kind: .versionUnavailable, stage: .version, version: nil,
                                           reason: StoredMessage("mampMigration.failure.versionOutput", "0"))
        let general = MAMPImportFailure.wrapping(LocalWebError("permission denied"), at: .copy)
        XCTAssertEqual(general.kind, .other)
        for (language, title, missingVersion, detectedVersion, failedStep, unsupported) in [
            ("ja", "MAMPからの取り込みを中止しました", "MySQLのバージョンを検出できませんでした。",
             "検出した MySQL サーバーのバージョン：",
             "失敗した段階", "Local Redmine Server \(LocalStack.version)は、このMAMPのMySQL構成に対応していません。"),
            ("en", "MAMP import was stopped", "The MySQL server version could not be detected.",
             "Detected MySQL server version:",
             "Failed step", "Local Redmine Server \(LocalStack.version) does not support this MAMP MySQL configuration."),
        ] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertEqual(MAMPImportFailure.title, title)
                XCTAssertTrue(compatibility.body.contains("9.1.1"))
                XCTAssertTrue(compatibility.body.contains(unsupported))
                XCTAssertTrue(compatibility.body.contains("mysql.log"))
                XCTAssertTrue(unavailable.body.contains(missingVersion))
                XCTAssertTrue(general.body.contains(failedStep))
                XCTAssertTrue(general.body.contains("permission denied"))
                XCTAssertFalse(general.body.contains(missingVersion))
                XCTAssertFalse(general.body.contains(detectedVersion))
                XCTAssertFalse(general.body.contains(unsupported))
            }
        }
    }
}
