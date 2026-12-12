import Foundation

protocol OperationPlan: Codable, Equatable {
    var token: UUID? { get set }
    func matches(_ expected: Self) -> Bool
}

extension OperationPlan {
    func matches(_ expected: Self) -> Bool { self == expected }
}

extension LocalStack {
    func remember<P: OperationPlan>(_ plan: P, at file: URL) throws -> P {
        var saved = plan
        saved.token = UUID()
        try encode(saved, to: file)
        return saved
    }

    // Called with the local operation lock held, before the first side effect.
    func consume<P: OperationPlan>(_ current: P, token: UUID, at file: URL) throws {
        let decoder = JSONDecoder()
        guard let data = try? Data(contentsOf: file),
              (try? decoder.decode(PlanToken.self, from: data))?.token == token else {
            throw LocalWebError(StoredMessage("localAdoption.plan-missing-used-or-replaced-reopen-plan"))
        }
        guard var expected = try? decoder.decode(P.self, from: data) else {
            throw LocalWebError(StoredMessage("operationPlan.plan-changed-reopen-plan"))
        }
        expected.token = nil
        guard current.matches(expected) else { throw LocalWebError(StoredMessage("operationPlan.plan-changed-reopen-plan")) }
        try fs.removeItem(at: file)
    }
}

private struct PlanToken: Decodable {
    let token: UUID
}
