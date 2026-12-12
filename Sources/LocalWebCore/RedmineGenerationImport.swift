import Foundation

struct ExternalRedmineGeneration {
    let receipt: RedmineGenerationReceipt
    let archive: URL

    init(_ selected: URL) throws {
        if selected.pathExtension == "lws" { throw LocalWebError(StoredMessage("redmine.migration.legacy-full")) }
        let name = selected.lastPathComponent
        guard let suffix = [".redmine.tar.gz", ".json"].first(where: { name.hasSuffix($0) }),
              let id = UUID(uuidString: String(name.dropLast(suffix.count))),
              name == id.uuidString + suffix else { throw LocalWebError(StoredMessage("redmine.invalid-backup-receipt")) }
        let parent = selected.deletingLastPathComponent()
        receipt = try redmineBackupJSON(RedmineGenerationReceipt.self, from: parent.appending(path: "\(id).json"))
        let source = receipt.generation
        guard source.id == id, source.parent != id, source.createdAt.timeIntervalSinceReferenceDate.isFinite,
              source.format == RedmineGeneration.formatName, source.version == RedmineGeneration.formatVersion,
              matches(source.site, #"^[a-z][a-z0-9_-]{0,31}\z"#), source.database == "lw_" + source.site,
              receipt.archive.valid else { throw LocalWebError(StoredMessage("redmine.invalid-backup-receipt")) }
        archive = parent.appending(path: "\(id).redmine.tar.gz")
    }
}

extension LocalStack {
    public func suggestedRedmineImportID(from file: URL, generation: Bool) throws -> String {
        let source = try generation ? ExternalRedmineGeneration(file).receipt.generation.site : file.lastPathComponent
        let normalized = source.lowercased().replacingOccurrences(of: "[^a-z0-9_-]+", with: "_", options: .regularExpression)
        let base = matches(normalized, #"^[a-z]"#) ? normalized : "redmine_" + normalized
        let settings = try redmineSettings()
        let sites = try SiteRegistry(settings).sites
        let taken = Set(sites.flatMap { [$0.id, $0.name] })
        for index in 1...10_000 {
            let suffix = index == 1 ? "" : "_\(index)"
            let id = String(base.prefix(32 - suffix.count)) + suffix
            if !taken.contains(id), entryIsMissing(layout.root.appending(path: "redmine/\(id)")),
               entryIsMissing(settings.redmineBackups.appending(path: id)),
               entryIsMissing(settings.legacyRedmineBackups.appending(path: id)),
               entryIsMissing(layout.root.appending(path: "redmine-import/\(id)")),
               entryIsMissing(layout.root.appending(path: "redmine-unregistration/\(id).json")) { return id }
        }
        throw LocalWebError(StoredMessage("redmine.import.id"))
    }

    @discardableResult
    public func importRedmineGeneration(from file: URL, id selectedID: String? = nil, name: String? = nil,
                                        cipherKey: URL? = nil, withoutCipherKey: Bool = false, checkOnly: Bool = false,
                                        archive: URL? = nil, gemCache: URL? = nil,
                                        progress: (String) -> Void = { _ in }) throws -> String {
        try importRedmineGeneration(from: file, id: selectedID, name: name, cipherKey: cipherKey,
            withoutCipherKey: withoutCipherKey, checkOnly: checkOnly, archive: archive, gemCache: gemCache,
            warning: progress, progress: progress)
    }

    @discardableResult
    package func importRedmineGeneration(from file: URL, id selectedID: String? = nil, name: String? = nil,
                                         cipherKey: URL? = nil, withoutCipherKey: Bool = false, checkOnly: Bool = false,
                                         archive: URL? = nil, gemCache: URL? = nil, warning: (String) -> Void,
                                         progress: (String) -> Void = { _ in }) throws -> String {
        let termination = RedmineTermination()
        return try locked(wait: false) {
            let source = try ExternalRedmineGeneration(file)
            let id = try selectedID ?? suggestedRedmineImportID(from: file, generation: true)
            let settings = try redmineSettings()
            var site = Site(id: id, name: name ?? id, path: id, kind: .redmine, database: "lw_" + id,
                            creationId: UUID(), redmine: RedmineRegistration())
            try site.validate(in: settings)
            let active = try RedmineContext(settings: settings, site: site, home: layout.root)
            try requireNewRedmineDestination(active)
            if !checkOnly { try reconcileFullBackupWork(settings) }
            let work = try backupWork()
            return try Result {
                // Snapshot the selected bytes in private staging before checking and consuming them.
                let copy = work.appending(path: "generation.tar.gz")
                try RedmineArchive.copy(source.archive, to: copy, limit: source.receipt.archive.size) { termination.requested }
                let contents = try RedmineBackupManifest.decodeVerifiedContents(source.receipt, archive: copy, work: work) {
                    termination.requested
                }
                guard let recorded = contents.manifest.distribution else { throw CreationMismatch() }
                let release = try RedmineReleaseSource.current.resolve(recorded: recorded, in: work, termination: termination)
                site.redmine = .init(release)
                let sql = try ValidatedRedmineGenerationSQL(contents: contents, work: work, termination: termination)
                let cipher = try RedmineGenerationCipher(required: contents.manifest.requiresDatabaseCipherKey,
                    encrypted: sql.encryptedValues, file: cipherKey, withoutKey: withoutCipherKey)
                if checkOnly {
                    if cipher.needsDecryption {
                        warning(coreText("redmine.cipher-check-only"))
                    } else {
                        try cipher.verify(decrypt: { false }).forEach(warning)
                    }
                    return id
                }
                let sandbox = try redmineSQLSandboxArguments(settings, required: true)
                let candidate = try RedmineContext(settings: settings, site: site, home: layout.root,
                                                   workspace: work.appending(path: "candidate"))
                try installRedmineLocked(candidate, locale: contents.manifest.locale, ports: nil, archive: archive,
                                         gemCache: gemCache, termination: termination, preparingImport: true, progress: progress)
                let (journal, warnings) = try loadGeneration(contents, sql: sql, into: candidate, cipher: cipher,
                    sandbox: sandbox, work: work, termination: termination)
                guard !termination.requested else { throw LocalWebError(StoredMessage("redmine.import.cancelled")) }
                let destination = try RedmineContext(settings: settings, site: site, home: layout.root)
                try registerRedmineCandidate(candidate, as: destination, ready: journal)
                warnings.forEach(warning)
                return id
            }.finishing { try removeFullBackupWork(work, settings: settings) }
        }
    }

    func loadGeneration(_ contents: RedmineBackupContents, sql: ValidatedRedmineGenerationSQL,
                                into candidate: RedmineContext, cipher: RedmineGenerationCipher, sandbox: [String],
                                work: URL, termination: RedmineTermination, importing: Bool = true) throws -> (RedmineJournal, [String]) {
        let manifest = contents.manifest
        var journal = try candidate.journal()
        try requireRedminePrivate(candidate.attachments, mode: 0o700, type: S_IFDIR)
        guard try fs.contentsOfDirectory(atPath: candidate.attachments.path).isEmpty else { throw CreationMismatch() }
        try fs.removeItem(at: candidate.attachments)
        try fs.moveItem(at: contents.attachments, to: candidate.attachments)
        try writeRedminePrivate(JSONEncoder().encode(contents.options), to: candidate.restoredOptions)
        if let key = cipher.key { try writeRedminePrivate(Data(key.utf8), to: candidate.cipherKey) }
        let config = RedmineConfiguration(context: candidate, journal: journal)
        let warnings = try Result {
            try startRedmineDB(config, termination: termination) {
                try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
            }
            let db = RedmineDatabase(configuration: config)
            let defaults = "CHARACTER SET \(manifest.charset) COLLATE \(manifest.collation)"
            guard db.ownsSchema(), db.query("ALTER DATABASE `\(candidate.database)` \(defaults);").ok else {
                throw CreationMismatch()
            }
            try importRedmineSQL(sql.file, config: config, termination: termination, sandbox: sandbox)
            try verifyRestoredRedmine(contents, config: config, work: work, termination: termination)
            let warnings = try cipher.verify(in: config, termination: termination)
            if importing { try disableImportIntegrations(["webhooks_enabled": true, "autofetch_changesets": true], db: db) }
            return warnings
        }.finishing { try cleanRedmineChildren(candidate) }
        journal.stage = .complete
        journal.requiresDatabaseCipherKey = manifest.requiresDatabaseCipherKey || cipher.key != nil || sql.encryptedValues > 0
        try writeRedmineJournal(journal, context: candidate)
        return (journal, warnings)
    }
}
