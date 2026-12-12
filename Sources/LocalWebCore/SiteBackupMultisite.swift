import Foundation

struct BackupMultisite: Codable, Equatable {
    enum Mode: String, Codable { case subdirectory, subdomain }
    let mode: Mode
    let siteCount: Int
    let networkURL: String

    var domain: String? {
        guard let url = URLComponents(string: networkURL), url.host == "localhost", let port = url.port else { return nil }
        return "localhost:\(port)"
    }

    func requireDestination(port: UInt16, path: String) throws {
        guard networkURL == "http://localhost:\(port)/\(path)/" else { throw backupError("network-url", networkURL) }
    }

    func validate(manifest: SiteBackupManifest) throws {
        guard manifest.kind == .wordpress, siteCount > 0, manifest.originalURL == networkURL,
              let host = domain, let port = UInt16(host.dropFirst("localhost:".count)), port >= 1024,
              networkURL == "http://localhost:\(port)/\(manifest.path)/",
              manifest.members.contains(where: { $0.path == "site/.htaccess" && $0.kind == .file })
        else { throw backupError("network-config", manifest.siteID) }
    }
}

struct BackupWordPressConfiguration {
    let source: MAMPWordPressSite
    let mode: BackupMultisite.Mode?
    let domain: String
    let path: String

    func networkMetadata(in db: Database) throws -> BackupMultisite? {
        let schema = source.database, prefix = source.tablePrefix
        guard validDatabase(schema), matches(prefix, #"^[A-Za-z0-9_]{0,48}\z"#) else { throw backupError("network-config", "$table_prefix") }
        let names = Set(try db.serverValue("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='\(schema)'")
            .split(separator: "\n").map(String.init))
        let required = Set(["site", "sitemeta", "blogs"].map { prefix + $0 })
        guard let mode else {
            guard names.isDisjoint(with: required) else { throw backupError("network-config", "wp-config.php") }
            return nil
        }
        let table = "`\(schema)`.`\(prefix)"
        let networkURL = "http://" + domain + path
        guard required.isSubset(of: names),
              try db.serverValue("SELECT id,domain,path FROM \(table)site`") == "1\t\(domain)\t\(path)",
              try db.serverValue("SELECT meta_value FROM \(table)sitemeta` WHERE site_id=1 AND meta_key='siteurl'") == networkURL
        else { throw backupError("network-config", prefix + "site / " + prefix + "sitemeta") }
        let rows = try db.serverValue("SELECT blog_id,site_id,domain,path FROM \(table)blogs` ORDER BY blog_id")
            .split(separator: "\n")
        guard try db.serverValue("SELECT COUNT(*) FROM \(table)blogs`") == String(rows.count),
              rows.first == "1\t1\t\(domain)\t\(path)" else { throw backupError("network-config", prefix + "blogs") }
        var urls = Set<String>()
        for row in rows {
            let columns = row.components(separatedBy: "\t")
            guard columns.count == 4, let id = UInt64(columns[0]), id > 0, String(id) == columns[0], columns[1] == "1"
            else { throw backupError("network-config", prefix + "blogs") }
            let host = columns[2], subpath = columns[3]
            if id != 1 {
                switch mode {
                case .subdirectory:
                    guard host == domain, subpath.hasPrefix(path),
                          matches(String(subpath.dropFirst(path.count)), #"^(?:[A-Za-z0-9_-]+/)+\z"#) else { throw backupError("network-config", prefix + "blogs") }
                case .subdomain:
                    guard subpath == path, host.hasSuffix("." + domain),
                          matches(String(host.dropLast(domain.count + 1)), #"^[a-z0-9]+(?:-[a-z0-9]+)*\z"#) else { throw backupError("network-config", prefix + "blogs") }
                }
            }
            let base = "http://" + host + subpath
            let blog = prefix + (id == 1 ? "" : "\(id)_")
            guard urls.insert(base).inserted, ["options", "posts", "postmeta"].allSatisfy({ names.contains(blog + $0) }) else {
                throw backupError("network-config", blog + "options/posts/postmeta")
            }
            let options = try db.serverValue("SELECT option_name,option_value FROM `\(schema)`.`\(blog)options` WHERE option_name IN ('home','siteurl') ORDER BY option_name")
                .components(separatedBy: "\n")
            guard options.count == 2, zip(["home", "siteurl"], options).allSatisfy({ key, row in
                row == key + "\t" + base || row == key + "\t" + base.dropLast()
            }) else { throw backupError("network-config", blog + "options") }
        }
        return BackupMultisite(mode: mode, siteCount: rows.count, networkURL: networkURL)
    }
}

extension LocalStack {
    func backupWordPressConfiguration(_ site: Site, folder: URL, settings: Settings,
                                      placingAt destination: URL? = nil) throws -> BackupWordPressConfiguration? {
        guard site.kind == .wordpress else { return nil }
        guard let schema = site.database else { throw backupError("wordpress", site.id) }
        let config = try MAMPWordPressConfig(folder: folder, managedSchema: schema)
        let definitions = try WordPressContentDirectory.requireNoDatabaseDropIn(in: config, placingAt: destination, inspectNetwork: true)
        let domain = "localhost:\(settings.sitePort)", path = "/\(site.path)/"
        var mode: BackupMultisite.Mode?
        if config.site.multisite {
            func literal(_ key: String, _ value: String) -> Bool {
                definitions[key] == "'" + value + "'" || definitions[key] == "\"" + value + "\""
            }
            guard definitions["MULTISITE"]?.lowercased() == "true", definitions["SITE_ID_CURRENT_SITE"] == "1",
                  definitions["BLOG_ID_CURRENT_SITE"] == "1", literal("DOMAIN_CURRENT_SITE", domain), literal("PATH_CURRENT_SITE", path),
                  ["VHOST", "SUNRISE", "WP_HOME", "WP_SITEURL"].allSatisfy({ definitions[$0] == nil }),
                  site.multisiteDomain == nil || site.multisiteDomain == domain,
                  ["true", "false"].contains(definitions["SUBDOMAIN_INSTALL"]?.lowercased()) else {
                throw backupError("network-config", "wp-config.php")
            }
            let file = try SiteBackupArchive.input(folder.appending(path: ".htaccess"))
            try file.close()
            mode = definitions["SUBDOMAIN_INSTALL"]?.lowercased() == "true" ? .subdomain : .subdirectory
        } else {
            let networkKeys = Set(definitions.keys).subtracting(["WP_HOME", "WP_SITEURL", "MULTISITE"])
            guard site.multisiteDomain == nil, networkKeys.isEmpty,
                  (definitions["MULTISITE"] ?? "false").lowercased() == "false" else { throw backupError("network-config", "wp-config.php") }
        }
        return BackupWordPressConfiguration(source: config.site, mode: mode, domain: domain, path: path)
    }
}
