import Foundation
import LocalWebCore

#if !REDMINE_IMPORT_HARNESS
import XCTest
@testable import LocalRedmineServer

final class RedmineImportPresentationTests: XCTestCase {
    func testPresentationStates() throws { try RedmineImportPresentationChecks.run() }
}
#endif

enum RedmineImportPresentationChecks {
    struct Failure: Error {}

    static func run() throws {
        let decoder = JSONDecoder()
        let valid = try decoder.decode(RedmineImportReport.self, from: report(passed: true))
        let invalid = try decoder.decode(RedmineImportReport.self, from: report(passed: false))
        try equal(RedmineImportPresentation(report: nil, progress: nil, running: false), .awaitingCheck)
        try equal(RedmineImportPresentation(report: valid, progress: nil, running: false), .ready)
        try equal(RedmineImportPresentation(report: invalid, progress: nil, running: false), .rejected)
        try equal(RedmineImportPresentation(report: valid, progress: nil, running: true), .running)
        let stages: [(String, RedmineImportPresentation)] = [("prepared", .retry), ("complete", .complete)]
        for (stage, expected) in stages {
            let progress = try decoder.decode(RedmineImportProgress.self, from: Data("""
                {"site":"fixture","name":"Fixture","attempt":"820E4244-D943-4CF8-B9D5-5159CB84C832",
                 "started":0,"completed":"\(stage)"}
                """.utf8))
            try equal(RedmineImportPresentation(report: valid, progress: progress, running: false), expected)
        }
    }

    private static func equal(_ actual: RedmineImportPresentation, _ expected: RedmineImportPresentation) throws {
        guard actual == expected else { throw Failure() }
    }

    private static func report(passed: Bool) -> Data {
        Data("""
        {"checks":[{"item":"input","passed":\(passed)}],"ignoredFiles":[],"counts":{},"attachmentFiles":0,
         "attachmentBytes":0,"missingAttachments":0,"unreferencedAttachments":0,"encryptedValues":0,
         "missingMigrations":0,"unknownMigrations":0,"plugins":[],"requiredBytes":0,"availableBytes":0,
         "originallyEnabled":{}}
        """.utf8)
    }
}
