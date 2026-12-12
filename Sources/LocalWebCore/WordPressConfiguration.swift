import Foundation

let localWordPressConnectionBlock = """
        $localweb_config_path = getenv('LOCALREDMINE_SITE_CONFIG');
        if (!$localweb_config_path || !is_readable($localweb_config_path)) {
            http_response_code(503);
            exit('Local Redmine Server の DB 設定が見つかりません。');
        }
        $localweb_database = require $localweb_config_path;
        define('DB_NAME', $localweb_database['database']);
        define('DB_USER', $localweb_database['user']);
        define('DB_PASSWORD', $localweb_database['password']);
        define('DB_HOST', 'localhost:' . $localweb_database['socket']);
        unset($localweb_config_path, $localweb_database);
        """

func localWordPressConfig(_ text: String) throws -> String {
    let pattern = #"""
        (?m)^\h*(?i:define)\h*\(\s*(['"])(DB_NAME|DB_USER|DB_PASSWORD|DB_HOST)\1\s*,\s*
        """# + #"('(?:\\[^\r\n]|[^'\\\r\n])*'|"[^"\\$\r\n]*")\s*\)\s*;(?=\h*(?://[^\r\n]*|[#][^\r\n]*)?\r?$)"#
    let definitions = wordpressMatches(pattern, in: text)
    let constants = wordpressMatches(#"(?i)\bdefine\s*\(\s*['"](DB_NAME|DB_USER|DB_PASSWORD|DB_HOST)['"]\s*,"#, in: text)
    let names = Set(definitions.compactMap { Range($0.range(at: 2), in: text).map { String(text[$0]) } })
    guard !text.contains("<<<"), constants.count == 4, definitions.count == 4, names.count == 4,
          !text.contains("getenv('LOCALREDMINE_SITE_CONFIG')") else {
        throw LocalWebError(StoredMessage("wordPressConfiguration.each-four-database-constants-wp-config-php"))
    }
    let revised = NSMutableString(string: text)
    for (index, definition) in definitions.enumerated().reversed() {
        revised.replaceCharacters(in: definition.range, with: index == 0 ? localWordPressConnectionBlock : "")
    }
    let ns = text as NSString
    let passwordDefinition = definitions.first { ns.substring(with: $0.range(at: 2)) == "DB_PASSWORD" }!
    let literal = ns.substring(with: passwordDefinition.range(at: 3))
    let raw = String(literal.dropFirst().dropLast())
    // PHP single quotes decode only escaped quotes and backslashes.
    let password = raw.replacingOccurrences(of: #"\\(['\\])"#, with: "$1", options: .regularExpression)
    let result = revised as String
    if password.count >= 5, result.contains(password) || result.contains(raw) {
        throw LocalWebError(StoredMessage("wordPressConfiguration.revised-wp-config-php-still-contains-source"))
    }
    return result
}

func wordpressMatches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
    let range = NSRange(text.startIndex..., in: text)
    // Skip definitions that appear inside comments or quoted PHP strings.
    let tokens = try! NSRegularExpression(pattern: #"""
        '(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|/\*[\s\S]*?\*/|//[^\r\n]*|[#](?!\[)[^\r\n]*
        """#).matches(in: text, range: range)
    return try! NSRegularExpression(pattern: pattern).matches(in: text, range: range).filter { match in
        !tokens.contains { NSLocationInRange(match.range.location, $0.range) }
    }
}
