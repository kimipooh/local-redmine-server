import Foundation
import XCTest
@testable import LocalWebCore

final class FolderIdentityTests: XCTestCase {
    func testLegacyIdentityIgnoresDeviceButChecksInodeAndBothBirthTimeFields() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let current = try FolderIdentity(root)
        var legacy = try fields(of: current)
        legacy.removeValue(forKey: "volumeUUID")
        legacy["device"] = current.device ^ 1
        XCTAssertEqual(try decodeIdentity(legacy), current)

        for field in ["inode", "birthSeconds", "birthNanoseconds"] {
            var replaced = legacy
            replaced[field] = try XCTUnwrap(legacy[field] as? NSNumber).uint64Value ^ 1
            XCTAssertNotEqual(try decodeIdentity(replaced), current, field)
        }
    }

    func testNewIdentityRoundTripsAndChecksVolumeButIgnoresDevice() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let current = try FolderIdentity(root)
        let uuid = try XCTUnwrap(current.volumeUUID)
        let encoded = try JSONEncoder().encode(current)
        let decoded = try JSONDecoder().decode(FolderIdentity.self, from: encoded)
        XCTAssertEqual(decoded, current)
        XCTAssertEqual(decoded.volumeUUID, uuid)

        var record = try fields(of: current)
        record["device"] = current.device ^ 1
        XCTAssertEqual(try decodeIdentity(record), current)
        record["volumeUUID"] = "00000000-0000-0000-0000-000000000000"
        XCTAssertNotEqual(try decodeIdentity(record), current)
    }

    private func fields(of identity: FolderIdentity) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)) as? [String: Any])
    }

    private func decodeIdentity(_ fields: [String: Any]) throws -> FolderIdentity {
        try JSONDecoder().decode(FolderIdentity.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}
