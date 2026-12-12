import Foundation
import LocalWebCore

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 3 else { exit(2) }
let home = URL(fileURLWithPath: args[0]).standardizedFileURL
let cli = URL(fileURLWithPath: args[1]).standardizedFileURL
let fixture = FileManager.default.homeDirectoryForCurrentUser.appending(path: "lws-test")
guard home.resolvingSymlinksInPath().path == home.path,
      home.path.hasPrefix(fixture.path + "/dbadmin-"),
      cli.path.hasPrefix(fixture.path + "/dbadmin-") else { exit(2) }
let stack = LocalStack(home: home)
let site = args[2]
while let action = readLine() {
    switch action {
    case "site-start": try stack.start(site: site)
    case "site-stop": _ = try stack.stop()
    case "db-start": try stack.startDatabaseService(target: "stack")
    case "db-stop": try stack.stopDatabaseService(target: "stack")
    case "open": _ = try stack.openDatabaseAdmin()
    case "close": try stack.stopDatabaseAdmin()
    case "redmine-start": try stack.startRedmine(id: site, executable: cli)
    case "redmine-stop": _ = try stack.stopRedmine(id: site)
    default: exit(2)
    }
    print("OK")
    fflush(stdout)
}
