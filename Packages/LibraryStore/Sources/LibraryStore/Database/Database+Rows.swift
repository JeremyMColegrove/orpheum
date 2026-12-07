import GRDB

extension Database {
    /// Adds the server's row if it's new: everything cached hangs off it.
    func ensureServer(_ id: String) throws {
        try execute(sql: "INSERT OR IGNORE INTO server (id) VALUES (?)", arguments: [id])
    }

    /// Deletes the rows `candidates` selects (`id, key` from `table`) whose key isn't in `keep`.
    /// Returns how many.
    func deleteRows(from table: String, _ candidates: String, arguments: StatementArguments,
                    keeping keep: Set<String>) throws -> Int {
        let gone = try Row.fetchAll(self, sql: candidates, arguments: arguments)
            .filter { !keep.contains($0["key"]) }.map { $0["id"] as Int64 }
        for id in gone {
            try cachedStatement(sql: "DELETE FROM \(table) WHERE id = ?").execute(arguments: [id])
        }
        return gone.count
    }
}
