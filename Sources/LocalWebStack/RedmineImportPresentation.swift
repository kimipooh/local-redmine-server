import LocalWebCore

enum RedmineImportPresentation: Equatable {
    case awaitingCheck, rejected, ready, running, retry, complete

    init(report: RedmineImportReport?, progress: RedmineImportProgress?, running: Bool) {
        if running { self = .running }
        else if let progress { self = progress.completed == .complete ? .complete : .retry }
        else if let report { self = report.passed ? .ready : .rejected }
        else { self = .awaitingCheck }
    }
}
