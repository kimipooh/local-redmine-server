import Darwin
import Foundation
@testable import LocalWebCore

// Pauses only the synthetic process so the parent test can kill it after a durable checkpoint.
let args = Array(CommandLine.arguments.dropFirst())
guard [4, 6].contains(args.count), let generation = UUID(uuidString: args[2]) else { exit(2) }
let home = URL(fileURLWithPath: args[0]).standardizedFileURL
let bases = ["dbadmin-2101", "dbadmin-0101"].map { FileManager.default.homeDirectoryForCurrentUser.appending(path: "lws-test/" + $0) }
guard home.resolvingSymlinksInPath().path == home.path,
      bases.contains(where: { home.path.hasPrefix($0.path + "/bk-") }), home.lastPathComponent == "a" else { exit(2) }
var stack = LocalStack(home: home)
stack.backupCheckpoint = { phase in
    if phase == args[3] {
        print(phase)
        fflush(stdout)
        raise(SIGSTOP)
    }
}
_ = try stack.siteBackup(action: "restore", site: args[1], generation: generation, confirmSharedFiles: true,
                         executable: args.count == 6 ? URL(fileURLWithPath: args[4]) : nil,
                         gemCache: args.count == 6 ? URL(fileURLWithPath: args[5]) : nil)
