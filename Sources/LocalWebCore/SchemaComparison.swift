import Foundation

struct SchemaTable: Codable {
    let properties: String
    let columns: [String]
    let indexes: [String]
    let rows: UInt64
}

struct SchemaSnapshot: Codable {
    let collation: String
    let tables: [String: SchemaTable]
}

func schemaSnapshot(_ schema: String, query: (String) throws -> [String]) throws -> SchemaSnapshot {
    guard validDatabase(schema) else { throw LocalWebError(StoredMessage("schemaComparison.invalid-database-name")) }
    let filter = "TABLE_SCHEMA = '\(schema)'"
    guard let collation = try query("""
        SELECT DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)'
        """).first else { throw LocalWebError(StoredMessage("schemaComparison.database-was-not-found", String(describing: schema))) }
    let tables = try query("""
        SELECT t.TABLE_NAME, t.TABLE_TYPE, t.ENGINE, c.CHARACTER_SET_NAME, t.TABLE_COLLATION
        FROM information_schema.TABLES t LEFT JOIN information_schema.COLLATIONS c
        ON c.COLLATION_NAME = t.TABLE_COLLATION
        WHERE t.\(filter) ORDER BY t.TABLE_NAME
        """)
    let columns = try query("""
        SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, CHARACTER_SET_NAME,
            COLLATION_NAME, EXTRA, GENERATION_EXPRESSION
        FROM information_schema.COLUMNS WHERE \(filter) ORDER BY TABLE_NAME, ORDINAL_POSITION
        """)
    let indexes = try query("""
        SELECT TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX, COLUMN_NAME, NON_UNIQUE, INDEX_TYPE,
            SUB_PART, COLLATION, INDEX_COMMENT
        FROM information_schema.STATISTICS WHERE \(filter) ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
        """)
    func grouped(_ entries: [String]) -> [String: [String]] {
        Dictionary(grouping: entries, by: { String($0.prefix(while: { $0 != "\t" })) })
            .mapValues { $0.map { String($0.drop(while: { $0 != "\t" }).dropFirst()) } }
    }
    let byColumn = grouped(columns)
    let byIndex = grouped(indexes)
    var metadata: [String: SchemaTable] = [:]
    for (table, properties) in grouped(tables) {
        let escaped = table.replacingOccurrences(of: "`", with: "``")
        guard let row = try query("SELECT COUNT(*) FROM `\(schema)`.`\(escaped)`").first,
              let count = UInt64(row), properties.count == 1 else {
            throw LocalWebError(StoredMessage("schemaComparison.cannot-retrieve-table-row-count-or-definition", String(describing: table)))
        }
        metadata[table] = SchemaTable(properties: properties[0], columns: byColumn[table] ?? [],
                                      indexes: byIndex[table] ?? [], rows: count)
    }
    return SchemaSnapshot(collation: collation, tables: metadata)
}

func compareSchemas(_ source: SchemaSnapshot, _ target: SchemaSnapshot) -> (summary: String, details: String) {
    let names = Set(source.tables.keys).union(target.tables.keys).sorted()
    var summary = coreText("schemaComparison.table-mysql-rows-mariadb-rows-type-engine")
    summary += "| --- | ---: | ---: | --- | --- | --- |\n"
    var details = ""
    for name in names {
        let a = source.tables[name]
        let b = target.tables[name]
        let properties = a?.properties == b?.properties
        let columns = a?.columns == b?.columns
        let indexes = a?.indexes == b?.indexes
        summary += "| \(name) | \(a.map { String($0.rows) } ?? "—") | \(b.map { String($0.rows) } ?? "—") | \(properties ? coreText("schemaComparison.match") : coreText("schemaComparison.different")) | \(columns ? coreText("schemaComparison.match") : coreText("schemaComparison.different")) | \(indexes ? coreText("schemaComparison.match") : coreText("schemaComparison.different")) |\n"
        for (label, before, after) in [("table", a.map { [$0.properties] }, b.map { [$0.properties] }),
                                      ("column", a?.columns, b?.columns), ("index", a?.indexes, b?.indexes)]
            where before != after {
            details += "\n\(name)\t\(label)\n"
            details += (before ?? []).map { "MySQL\t" + $0 + "\n" }.joined()
            details += (after ?? []).map { "MariaDB\t" + $0 + "\n" }.joined()
        }
    }
    return (summary, details)
}
