import Darwin
import Foundation

// Interpret only declarations and static includes before the normal WordPress bootstrap.
// An unrecognized statement could change the content directory before wp-settings.php runs.
struct WordPressContentDirectory {
    private static let tokens = try! NSRegularExpression(pattern: #"""
        ([ \t\r\n]+|/\*[\s\S]*?\*/)|((?://|#(?!\[))[^\r\n]*)|((?i:<\?php)(?=[ \r\n\t]|\z)|\?>|'(?:\\[\s\S]|[^'\\])*'|"(?:\\[\s\S]|[^"\\$])*"|\$?[A-Za-z_][A-Za-z0-9_]*|-?[0-9]+(?:\.[0-9]+)?|[=!(){},;.])
        """#)
    private let root: URL
    private var content: URL?
    private var absoluteContent = false
    private var bootstrapped = false
    private var includes: Set<String> = []

    private var network: [String: String] = [:]
    private var inspectNetwork = false
    private static let networkKeys: Set<String> = ["MULTISITE", "SUBDOMAIN_INSTALL", "DOMAIN_CURRENT_SITE", "PATH_CURRENT_SITE",
        "SITE_ID_CURRENT_SITE", "BLOG_ID_CURRENT_SITE", "VHOST", "SUNRISE", "WP_HOME", "WP_SITEURL"]

    @discardableResult
    static func requireNoDatabaseDropIn(in config: MAMPWordPressConfig, placingAt destination: URL? = nil,
                                        inspectNetwork: Bool = false) throws -> [String: String] {
        let root = config.site.folder
        var resolver = Self(root: root)
        resolver.inspectNetwork = inspectNetwork
        try resolver.inspect(config.text, at: root.appending(path: "wp-config.php"))
        let content = resolver.content ?? root.appending(path: "wp-content")
        func requireInside(_ actual: URL, _ expected: URL) throws {
            guard inside(actual, expected) else {
                throw LocalWebError(StoredMessage("wordPressContentDirectory.outside-site", expected.path, actual.path))
            }
        }
        try requireInside(content, root)
        var entry = root
        for name in content.pathComponents.dropFirst(root.pathComponents.count) {
            entry.append(path: name)
            if let link = try? fs.destinationOfSymbolicLink(atPath: entry.path) {
                let target = URL(fileURLWithPath: link, relativeTo: entry.deletingLastPathComponent()).standardizedFileURL
                guard !link.hasPrefix("/"), fs.fileExists(atPath: target.path), inside(canonical(target), root) else {
                    throw LocalWebError(StoredMessage("wordPressContentDirectory.linked-content", root.path, entry.path, canonical(target).path))
                }
            }
        }
        try checkDropIn(content)
        guard !inspectNetwork || resolver.bootstrapped else { throw backupError("network-config", "wp-settings.php") }
        guard let destination else { return resolver.network }
        let finalFolder = canonical(destination)
        if resolver.absoluteContent {
            // An absolute path is unchanged by copying the site.
            try requireInside(content, finalFolder)
        }
        // Recheck the relative path using the destination volume's case rules.
        var existing = finalFolder
        while entryIsMissing(existing), existing.path != "/" { existing.deleteLastPathComponent() }
        guard let sensitive = try existing.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        else { throw resolver.unresolved(content, coreText("wordPressContentDirectory.cannot-determine-how-destination-compares-file-names")) }
        guard !sensitive else { return resolver.network }
        var staged = root
        let locale = Locale(identifier: "en_US_POSIX")
        for name in Array(content.pathComponents.dropFirst(root.pathComponents.count)) + ["db.php"] {
            let matches = try fs.contentsOfDirectory(atPath: staged.path).filter {
                $0.compare(name, options: .caseInsensitive, locale: locale) == .orderedSame
            }
            guard matches.count <= 1 else {
                throw resolver.unresolved(content, coreText("wordPressContentDirectory.multiple-matching-locations-exist-after-placement"))
            }
            guard let match = matches.first else { return resolver.network }
            staged.append(path: match)
        }
        throw LocalWebError(StoredMessage("wordPressContentDirectory.import-blocked-by-database-drop-its-own", staged.path))
    }

    private static func checkDropIn(_ content: URL) throws {
        let dropIn = content.appending(path: "db.php")
        var info = stat()
        if lstat(dropIn.path, &info) == 0 {
            throw LocalWebError(StoredMessage("wordPressContentDirectory.import-blocked-by-database-drop-its-own", dropIn.path))
        }
        guard errno == ENOENT else {
            throw LocalWebError(StoredMessage("wordPressContentDirectory.cannot-check-db-php-effective-content-directory", String(describing: dropIn.path)))
        }
    }

    private func unresolved(_ file: URL, _ reason: String) -> LocalWebError {
        LocalWebError(StoredMessage("wordPressContentDirectory.cannot-determine-effective-wp-content-dir-statically", String(describing: file.lastPathComponent), String(describing: reason)))
    }

    private mutating func inspect(_ text: String, at file: URL) throws {
        guard includes.count < 32, includes.insert(file.path).inserted else {
            throw unresolved(file, coreText("wordPressContentDirectory.configuration-files-contain-cycles-duplicates-or-too"))
        }
        let source = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let ns = source as NSString
        var offset = 0
        var words: [String] = []
        for token in Self.tokens.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            guard token.range.location == offset,
                  token.range(at: 2).location == NSNotFound || !ns.substring(with: token.range).contains("?>") else {
                throw unresolved(file, coreText("wordPressContentDirectory.found-php-syntax-that-could-not-be"))
            }
            offset = NSMaxRange(token.range)
            if token.range(at: 3).location != NSNotFound { words.append(ns.substring(with: token.range)) }
        }
        guard offset == ns.length, words.first?.lowercased() == "<?php" else {
            throw unresolved(file, coreText("wordPressContentDirectory.found-php-syntax-that-could-not-be"))
        }
        var remaining = words.dropFirst()
        if remaining.last == "?>" { remaining = remaining.dropLast() }

        while let first = remaining.first {
            guard !bootstrapped else { throw unresolved(file, coreText("wordPressContentDirectory.settings-appear-after-wp-settings-php-loaded")) }
            if first.lowercased() == "if", let end = remaining.firstIndex(of: "}") {
                let block = Array(remaining[...end])
                guard isSafeConditional(block, at: file) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.cannot-interpret-conditional-settings"))
                }
                remaining = remaining[(end + 1)...]
                continue
            }
            guard let end = remaining.firstIndex(of: ";") else {
                throw unresolved(file, coreText("wordPressContentDirectory.cannot-find-end-configuration-statement"))
            }
            try inspectStatement(Array(remaining[..<end]), at: file)
            remaining = remaining[(end + 1)...]
        }
    }

    private mutating func inspectStatement(_ words: [String], at file: URL) throws {
        if let definition = Self.definition(words) {
            if inspectNetwork, Self.networkKeys.contains(definition.name) {
                guard network[definition.name] == nil, definition.value.count == 1 else {
                    throw backupError("network-config", definition.name)
                }
                network[definition.name] = definition.value[0]
            }
            switch definition.name {
            case "WP_CONTENT_DIR":
                guard content == nil, let path = resolve(definition.value, at: file, allowAbsolute: true) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.wp-content-dir-has-multiple-definitions-or"))
                }
                content = path
                absoluteContent = definition.value.count == 1 && Self.literal(definition.value[0])?.hasPrefix("/") == true
            case "DB_NAME", "DB_HOST", "DB_USER", "DB_PASSWORD":
                guard file.path == root.appending(path: "wp-config.php").path, Self.isScalar(definition.value) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.database-constants-must-be-in-wp-config"))
                }
            case "ABSPATH":
                guard isRootDefinition(words, file: file) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.cannot-verify-that-abspath-points-site-root"))
                }
            case "WPINC":
                guard definition.value.count == 1, Self.literal(definition.value[0]) == "wp-includes" else {
                    throw unresolved(file, coreText("wordPressContentDirectory.cannot-verify-that-wpinc-points-standard-wp"))
                }
            default:
                guard Self.isScalar(definition.value) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.constant-defined-using-an-unresolved-expression"))
                }
            }
        } else if words.count == 3, words[0] == "$table_prefix", words[1] == "=",
                  Self.literal(words[2]) != nil {
            return
        } else if let first = words.first, ["require", "require_once", "include", "include_once"].contains(first.lowercased()) {
            var expression = Array(words.dropFirst())
            if expression.first == "(", expression.last == ")" {
                expression = Array(expression.dropFirst().dropLast())
            }
            guard let path = resolve(expression, at: file), inside(path, root) else {
                throw unresolved(file, coreText("wordPressContentDirectory.cannot-resolve-path-an-included-configuration-file"))
            }
            if path.path == root.appending(path: "wp-settings.php").path {
                guard file.path == root.appending(path: "wp-config.php").path,
                      ["require", "require_once"].contains(first.lowercased()) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.cannot-verify-wordpress-startup-location"))
                }
                bootstrapped = true
            } else {
                var info = stat()
                guard canonical(path).path == path.path, lstat(path.path, &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG,
                      let text = try? String(contentsOf: path, encoding: .utf8) else {
                    throw unresolved(file, coreText("wordPressContentDirectory.cannot-check-included-configuration-file", String(describing: path.lastPathComponent)))
                }
                try inspect(text, at: path)
            }
        } else {
            throw unresolved(file, coreText("wordPressContentDirectory.cannot-interpret-configuration-statements-variables-function-calls"))
        }
    }

    // A defined() guard and a scalar definition cannot change the paths we resolve.
    // ABSPATH and WPINC control which bootstrap files run before WP_CONTENT_DIR is read.
    private func isSafeConditional(_ block: [String], at file: URL) -> Bool {
        guard block.count > 13,
              block.prefix(5).map({ $0.lowercased() }) == ["if", "(", "!", "defined", "("],
              let guarded = Self.literal(block[5]), Array(block[6...8]) == [")", ")", "{"],
              block[block.count - 2] == ";" else { return false }
        let statement = Array(block[9..<block.count - 2])
        guard let definition = Self.definition(statement), definition.name == guarded else { return false }
        if inspectNetwork, Self.networkKeys.contains(guarded) { return false }
        switch guarded {
        case "WP_CONTENT_DIR": return false
        case "ABSPATH": return isRootDefinition(statement, file: file)
        case "WPINC": return definition.value.count == 1 && Self.literal(definition.value[0]) == "wp-includes"
        default: return Self.isScalar(definition.value)
        }
    }

    private static func isScalar(_ words: [String]) -> Bool {
        guard words.count == 1, let value = words.first else { return false }
        return value.hasPrefix("'") || value.hasPrefix("\"") ||
            ["true", "false", "null"].contains(value.lowercased()) ||
            matches(value, #"\A-?[0-9]+(?:\.[0-9]+)?\z"#)
    }

    private func isRootDefinition(_ words: [String], file: URL) -> Bool {
        guard let definition = Self.definition(words), definition.name == "ABSPATH",
              let last = definition.value.last, Self.literal(last) == "/" else { return false }
        return resolve(definition.value, at: file)?.path == root.path &&
            definition.value.first != "ABSPATH"
    }

    private func resolve(_ words: [String], at file: URL, allowAbsolute: Bool = false) -> URL? {
        let parent = file.deletingLastPathComponent()
        switch words.map({ $0.lowercased() }) {
        case ["__dir__"], ["dirname", "(", "__file__", ")"]: return parent
        default: break
        }
        guard let last = words.last, let suffix = Self.literal(last),
              !suffix.split(separator: "/").contains("..") else { return nil }
        if words.count == 1, allowAbsolute, suffix.hasPrefix("/") {
            return URL(fileURLWithPath: suffix).standardizedFileURL
        }
        let base = Array(words.dropLast())
        let path: String
        switch base.map({ $0.lowercased() }) {
        case ["__dir__", "."], ["dirname", "(", "__file__", ")", "."]:
            guard suffix.hasPrefix("/") else { return nil }
            path = parent.path + suffix
        case ["abspath", "."] where base.first == "ABSPATH":
            path = root.path + "/" + suffix
        default:
            return nil
        }
        let resolved = URL(fileURLWithPath: path).standardizedFileURL
        return inside(resolved, root) ? resolved : nil
    }

    private static func definition(_ words: [String]) -> (name: String, value: [String])? {
        guard words.count >= 6, words[0].lowercased() == "define", words[1] == "(",
              let name = literal(words[2]), words[3] == ",", words.last == ")" else { return nil }
        return (name, Array(words[4..<words.count - 1]))
    }

    private static func literal(_ token: String) -> String? {
        guard token.hasPrefix("'") || token.hasPrefix("\""),
              !token.contains("\\"), !token.contains("\0") else { return nil }
        return String(token.dropFirst().dropLast())
    }
}
