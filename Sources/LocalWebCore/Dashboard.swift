import Foundation

public struct GenerationSummary: Sendable, Identifiable {
    public let id: String
    public let createdAt: Date
    public let host: String
    public let parent: String?
    public var pruned = false
}

extension GenerationSummary {
    init(_ generation: Generation) {
        self.init(id: generation.id, createdAt: generation.createdAt, host: generation.host, parent: generation.parent)
    }
}

public struct SiteGenerations: Sendable {
    public let local: String?
    public let unsaved: Bool
    public let pending: Bool
    public let newer: Bool
    public let branched: Bool
    public let issues: [String]
    public let blocked: String?
    public let entries: [GenerationSummary]
    public var latest: GenerationSummary? = nil
    public var heads: [String] = []
    public var fingerprint: String? = nil
    public var canStartFromLatest = false
    public var uploadWarnings: [String] = []
    public var adoptedBranch: GenerationSummary? = nil
}

public struct DatabaseSaveReport: Sendable {
    var messages: [String] = []
    var uploads: [Bool] = []
    public var requiresAttention: Bool { uploads.contains(false) || skippedSave }
    var skippedSave = false

    public var text: String? {
        guard !messages.isEmpty else { return nil }
        var lines = messages
        if !uploads.isEmpty {
            if uploads.allSatisfy({ $0 }) {
                lines.append(coreText("stack.save-sync-confirmed"))
            } else {
                lines.append(coreText("stack.save-sync-unconfirmed"))
                lines.append(Localization.syncReminder)
            }
        }
        return lines.joined(separator: "\n")
    }
}

public struct DashboardSite: Sendable, Identifiable {
    public let id: String
    public let name: String
    public let php: String?
    public let usesDatabase: Bool
    public let url: URL
    public let published: Bool
    public let generations: SiteGenerations?
    public let lastError: String?
    var recordedSaveFailure: String? = nil
    public var saveFailure: String? { recordedSaveFailure ?? lastError.flatMap(SaveFailure.display) }
    public var canAdoptLocalData = false
    public var canArchiveLocalData = false
    public var kind: SiteKind = .php
    public var redmineVersion: String?
    public var redmineCreationID: UUID?
    public var redmineTrial: RedmineTrial?
    package var registrationMismatch = false
    public var redmineUnregistrationStage: RedmineUnregistrationStage?
}

package enum DashboardDataFolder: String, Sendable {
    case ready, missing, denied, readOnly, noRegistry, mismatch

    package var hasRegistry: Bool { self == .ready || self == .readOnly }
    package var allowsLocalRestore: Bool { self == .missing || self == .noRegistry }
}

public struct DashboardConfiguration: Sendable {
    package var dataFolder: DashboardDataFolder = .ready
    public let sharedRoot: URL
    public let sitePort: UInt16
    public let healthPort: UInt16
    public var interruptedRestores: [String] = []
    public var recoveryProblems: [String] = []
    public let interruptedDeletions: [String]
    public let sites: [DashboardSite]
}

public struct ShutdownSaveFailure: LocalizedError {
    public let attemptedSites: Set<String>
    public let errorDescription: String?
    public let requiresDatabaseRestart: Bool
}
