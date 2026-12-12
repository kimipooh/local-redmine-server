import Darwin
import Foundation

func adjustMAMPRewriteRules(at file: URL, home: String, url: URL, backup: URL, job: URL) throws -> [String] {
    guard !entryIsMissing(file) else { return [] }
    let newPath = url.path + "/"
    var warnings: [String] = []
    var changes: [String] = []
    let review = coreText("mampRewriteRules.check-htaccess")
    if let homePath = URLComponents(string: home)?.percentEncodedPath {
        let oldPath = homePath.replacingOccurrences(of: #"/+\z"#, with: "", options: .regularExpression) + "/"
        guard oldPath != newPath else { return [] }
        var info = stat()
        if lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
            let original = try Data(contentsOf: file)
            let bom: [UInt8] = [0xef, 0xbb, 0xbf]
            let hasBOM = original.starts(with: bom)
            if let text = String(data: original.dropFirst(hasBOM ? bom.count : 0), encoding: .utf8) {
                let result = rewriteMAMPRules(text, from: oldPath, to: newPath)
                warnings = result.warnings
                changes = result.changes
                if !changes.isEmpty {
                    try original.write(to: backup, options: .withoutOverwriting)
                    guard chmod(backup.path, 0o400) == 0 else {
                        throw LocalWebError(StoredMessage("mampRewriteRules.cannot-make-htaccess-backup-read-only"))
                    }
                    var revised = Data(hasBOM ? bom : [])
                    revised.append(contentsOf: result.text.utf8)
                    try revised.write(to: file, options: .atomic)
                    try fs.setAttributes([.posixPermissions: Int(info.st_mode & 0o7777)], ofItemAtPath: file.path)
                }
            } else {
                warnings.append(coreText("mampRewriteRules.file-could-not-be-read-as-utf", String(describing: review)))
            }
        } else {
            warnings.append(coreText("mampRewriteRules.file-could-not-be-read-as-regular", String(describing: review)))
        }
    } else {
        warnings.append(coreText("mampRewriteRules.source-url-path-could-not-be-identified", String(describing: review)))
    }

    var record = changes
    record += warnings.map { coreText("mampRewriteRules.warning", String(describing: $0)) }
    if !record.isEmpty {
        try save(record.joined(separator: "\n") + "\n", to: job.appending(path: "wp-htaccess.txt"))
    }
    return warnings
}

private func rewriteMAMPRules(_ text: String, from oldPath: String, to newPath: String)
    -> (text: String, changes: [String], warnings: [String]) {
    let range = NSRange(text.startIndex..., in: text)
    let markers = try! NSRegularExpression(pattern: #"(?m)^[ \t]*#[ \t]+(BEGIN|END) WordPress[ \t]*$"#)
        .matches(in: text, range: range)
    let original = text as NSString
    guard markers.count.isMultiple(of: 2), markers.enumerated().allSatisfy({ index, marker in
        original.substring(with: marker.range(at: 1)) == (index.isMultiple(of: 2) ? "BEGIN" : "END")
    }) else {
        return (text, [], [coreText("mampRewriteRules.cannot-identify-boundaries-wordpress-block-check-htaccess")])
    }
    let blocks = stride(from: 0, to: markers.count, by: 2).map { index in
        NSMaxRange(markers[index].range)..<markers[index + 1].range.location
    }
    let directives = try! NSRegularExpression(pattern: #"(?im)^[ \t]*(RewriteBase|RewriteRule)\b[^\r\n]*"#)
    let argument = #""(?:\\.|[^"\\])*"|[^ \t]+"#
    let arguments = try! NSRegularExpression(pattern: argument)
    let oldBase = String(oldPath.dropLast())
    let escaped = NSRegularExpression.escapedPattern(for: oldBase)
    let oldReference = try! NSRegularExpression(pattern: oldPath == "/"
        ? #"(?:^|[ \t"])/(?!/)"#
        : escaped + #"(?=[^A-Za-z0-9_.%~-]|$)"#)
    let rewritten = NSMutableString(string: text)
    var edits: [(range: NSRange, value: String)] = []
    var changes: [String] = []
    var outside = false
    var custom = false
    for line in directives.matches(in: text, range: range) {
        let isBase = original.substring(with: line.range(at: 1)).lowercased() == "rewritebase"
        let fields = arguments.matches(in: text, range: line.range)
        let targetIndex = isBase ? 1 : 2
        guard fields.indices.contains(targetIndex) else { continue }
        var targetRange = fields[targetIndex].range
        if targetRange.length >= 2, original.substring(with: targetRange).hasPrefix("\""),
           original.substring(with: targetRange).hasSuffix("\"") {
            targetRange = NSRange(location: targetRange.location + 1, length: targetRange.length - 2)
        }
        let target = original.substring(with: targetRange)
        let refersToOldPath = oldReference.firstMatch(in: text, range: line.range) != nil
        guard blocks.contains(where: { $0.contains(line.range.location) }) else {
            outside = outside || refersToOldPath
            continue
        }

        let updated: String
        if isBase && (target == oldPath || (!oldBase.isEmpty && target == oldBase)) {
            updated = newPath
        } else if !isBase && oldPath == "/" &&
                    (target == "/index.php" || target.hasPrefix("/index.php?")) {
            updated = newPath + target.dropFirst()
        } else if !isBase && oldPath != "/" && target.hasPrefix(oldPath) {
            updated = newPath + target.dropFirst(oldPath.count)
        } else if !isBase && oldPath != "/" && (target == oldBase || target.hasPrefix(oldBase + "?")) {
            updated = String(newPath.dropLast()) + target.dropFirst(oldBase.count)
        } else {
            custom = custom || refersToOldPath || (isBase && target.hasPrefix("/"))
            continue
        }
        edits.append((targetRange, updated))
        let lineNumber = original.substring(to: line.range.location).components(separatedBy: "\n").count
        changes.append(coreText("mampRewriteRules.line", String(describing: lineNumber), String(describing: isBase ? "RewriteBase" : "RewriteRule")))
    }
    for edit in edits.reversed() { rewritten.replaceCharacters(in: edit.range, with: edit.value) }
    var warnings: [String] = []
    if outside {
        warnings.append(coreText("mampRewriteRules.rewritebase-or-rewriterule-outside-wordpress-block-contains"))
    }
    if custom {
        warnings.append(coreText("mampRewriteRules.rule-wordpress-block-contains-path-that-could"))
    }
    return (rewritten as String, changes, warnings)
}
