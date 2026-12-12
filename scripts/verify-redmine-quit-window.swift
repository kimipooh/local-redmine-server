import AppKit
import ApplicationServices
import CoreGraphics

let args = CommandLine.arguments
guard args.count >= 4, let pid = Int32(args[1]),
      let app = NSRunningApplication(processIdentifier: pid), app.bundleURL?.path == args[2] else { exit(2) }

func value<T>(_ element: AXUIElement, _ key: String, as type: T.Type = T.self) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
    return result as? T
}

func element(_ root: AXUIElement, role: String?, names: [String], depth: Int = 14) -> AXUIElement? {
    if role == nil || value(root, kAXRoleAttribute, as: String.self) == role {
        let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { value(root, $0, as: String.self) }
        if labels.contains(where: { label in names.contains(where: { label.contains($0) }) }),
           value(root, kAXEnabledAttribute, as: Bool.self) != false { return root }
    }
    guard depth > 0 else { return nil }
    let children = value(root, kAXChildrenAttribute, as: [AXUIElement].self) ?? []
    let sheets = value(root, "AXSheets", as: [AXUIElement].self) ?? []
    return (sheets + children).lazy.compactMap { element($0, role: role, names: names, depth: depth - 1) }.first
}

func windowID(main: Bool) -> UInt32? {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    for window in windows {
        guard window[kCGWindowOwnerPID as String] as? Int32 == pid,
              let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds), rect.width >= 210, rect.height >= 80,
              let id = window[kCGWindowNumber as String] as? UInt32 else { continue }
        if main, rect.width < 800 || rect.height < 520 { continue }
        return id
    }
    return nil
}

func press(_ element: AXUIElement) -> Bool {
    let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
    return result == .success || result == .cannotComplete
}

let action = args[3]
if action == "ready" { exit(app.isFinishedLaunching ? 0 : 3) }
guard AXIsProcessTrusted() else { exit(8) }
let root = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(root, 1)
let windows = value(root, kAXWindowsAttribute, as: [AXUIElement].self) ?? []
let names = Array(args.dropFirst(4))
switch action {
case "close", "close-capture":
    guard let window = windows.first(where: {
        value($0, kAXTitleAttribute, as: String.self) == "Local Redmine Server"
    }), let button = value(window, kAXCloseButtonAttribute, as: AXUIElement.self) else { exit(9) }
    if action == "close" { exit(press(button) ? 0 : 10) }
    guard let target = names.first, let id = windowID(main: true) else { exit(6) }
    let start = DispatchTime.now().uptimeNanoseconds
    // AXPress may wait for AppKit to reply to termination after the window has
    // already painted. Capture independently of that synchronous AX call.
    let closeAction = DispatchWorkItem { _ = press(button) }
    DispatchQueue.global(qos: .userInitiated).async(execute: closeAction)
    usleep(160_000)
    let snap = Process()
    snap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    snap.arguments = ["-x", "-l", String(id), target]
    try snap.run()
    snap.waitUntilExit()
    let end = DispatchTime.now().uptimeNanoseconds
    print("screenshot_ms=\((end - start) / 1_000_000)")
    exit(end - start < 1_000_000_000 && snap.terminationStatus == 0 ? 0 : 12)
case "press":
    guard let button = windows.lazy.compactMap({ element($0, role: kAXButtonRole, names: names) }).first else { exit(9) }
    exit(press(button) ? 0 : 10)
case "text":
    exit(windows.contains { element($0, role: nil, names: names) != nil } ? 0 : 9)
case "snapshot":
    guard let target = names.first, let id = windowID(main: false) else { exit(6) }
    let snap = Process()
    snap.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    snap.arguments = ["-x", "-l", String(id), target]
    try snap.run()
    snap.waitUntilExit()
    exit(snap.terminationStatus)
case "quit":
    exit(app.terminate() ? 0 : 4)
case "shortcut":
    guard app.activate(),
          let down = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: false) else { exit(5) }
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.postToPid(pid)
    up.postToPid(pid)
case "menu":
    guard let bar = value(root, kAXMenuBarAttribute, as: AXUIElement.self),
          let item = element(bar, role: kAXMenuItemRole, names: ["Quit Local Redmine Server", "Local Redmine Server を終了"])
    else { exit(9) }
    exit(press(item) ? 0 : 10)
default: exit(7)
}
