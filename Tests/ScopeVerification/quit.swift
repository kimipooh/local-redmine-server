import Foundation
@testable import LocalWebCore

let base = FileManager.default.homeDirectoryForCurrentUser.appending(path: "lws-test")
let path = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let run = path.deletingLastPathComponent().deletingLastPathComponent()
precondition(path.path == path.resolvingSymlinksInPath().path && path.lastPathComponent == "redmine-home")
precondition(run.deletingLastPathComponent().path == base.path)
let suffix = run.lastPathComponent.dropFirst("dbadmin-".count)
precondition(run.lastPathComponent == "gui-2200" ||
             (run.lastPathComponent.hasPrefix("dbadmin-") && !suffix.isEmpty && suffix.allSatisfy(\.isNumber)))
let stack = LocalStack(home: path)
let cli = path.deletingLastPathComponent().appending(path: "bin/localredmine")
let actions = Array(CommandLine.arguments.dropFirst(2))
switch actions {
case ["db-start"]:
    try stack.startDatabaseService(target: "redmine:unregister-main", executable: cli)
case ["interrupt-apache"], ["interrupt-database"]:
    let service = actions == ["interrupt-apache"] ? "apache" : "mariadb"
    let mode: RedmineSupervisorMode = service == "apache" ? .direct : .agent
    let site = try stack.redmineContext("unregister-main")
    guard let parent = try redmineSupervisor(mode, context: site), parent.executable == cli.path,
          let ack = try site.acknowledgement(for: parent), ack.scope == .full, ack.failure == nil,
          let receipt = readRecord(service, site.files), let child = owned(receipt),
          receipt.launchRoot == (try FolderIdentity(site.files.root)),
          service == "apache" || ack.database == child else { throw CreationMismatch() }
    let ppid = command(URL(fileURLWithPath: "/bin/ps"), ["-p", String(child.pid), "-o", "ppid="])
    guard ppid.ok, Int32(ppid.text.trimmingCharacters(in: .whitespacesAndNewlines)) == parent.pid else { throw CreationMismatch() }
    try requireServiceOrigin(service, files: site.files, process: child)
    guard signalOwned(child, SIGTERM) else { throw CreationMismatch() }
case []:
    stack.beginDatabaseAdminTermination()
    _ = try stack.shutDown(saveChanges: true)
default:
    throw CreationMismatch()
}
