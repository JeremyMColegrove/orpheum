import Foundation
import GRDB
import MediaCore

/// Turns a `LibraryFilter` into SQL over `item`. Kept apart from execution so tests can read the SQL.
struct QueryBuilder {
    private(set) var joins: [String] = []
    private(set) var conditions: [String] = []
    private(set) var arguments: [(any DatabaseValueConvertible)?] = []
    private var orderArguments: [(any DatabaseValueConvertible)?] = []
    /// Sort keys: an expression and its direction ("ASC", "DESC" or "" for ascending).
    private var order: [(expression: String, direction: String)] = []

    /// Columns every item query returns; see `LibraryStore.decodeItems`.
    static let itemColumns = "item.payload, item.playCount, item.resumePosition, item.lastPlayedAt, item.viewedLeafCount"

    init(_ filter: LibraryFilter) {
        addSearch(filter)
        addScope(filter)
        addWatch(filter.watch)
        addRanges(filter)
        addTags(filter)
        addMedia(filter)
        addOrder(filter)
    }

    func select(limit: Int, offset: Int) -> (sql: String, arguments: StatementArguments) {
        let sql = "SELECT \(Self.itemColumns) FROM item \(joins.joined(separator: " ")) \(whereClause) ORDER BY \(orderClause) LIMIT ? OFFSET ?"
        return (sql, StatementArguments(arguments + orderArguments + [limit, offset]))
    }

    private var orderClause: String {
        order.map { "\($0.expression) \($0.direction)" }.joined(separator: ", ")
    }

    /// The matches' IDs and types with their sort keys as columns o0, o1…, for windows over them:
    /// FTS5's `bm25` can't be called in a query with a window function, so it is computed a level
    /// down. Only IDs are sorted; the chosen rows' payloads are read after (`JOIN item`), not
    /// carried through the sort for every match.
    private var ranked: (sql: String, arguments: [(any DatabaseValueConvertible)?]) {
        let keys = order.enumerated().map { "\($1.expression) AS o\($0)" }.joined(separator: ", ")
        return ("SELECT item.id AS id, item.type AS type, \(keys) FROM item \(joins.joined(separator: " ")) \(whereClause)",
                orderArguments + arguments)
    }

    private func rankedOrder(_ table: String = "") -> String {
        order.indices.map { "\(table)o\($0) \(order[$0].direction)" }.joined(separator: ", ")
    }

    /// A page with the number of matches in the same pass (`total`, on every row): one search of
    /// the index instead of two.
    func selectWithTotal(limit: Int, offset: Int) -> (sql: String, arguments: StatementArguments) {
        let ranked = ranked
        let sql = """
            SELECT \(Self.itemColumns), r.total FROM (
                SELECT *, COUNT(*) OVER () AS total FROM (\(ranked.sql)) ORDER BY \(rankedOrder()) LIMIT ? OFFSET ?
            ) r JOIN item ON item.id = r.id ORDER BY \(rankedOrder("r."))
            """
        return (sql, StatementArguments(ranked.arguments + [limit, offset]))
    }

    /// The first `limit` of each item type, in this filter's order within a type, with the number
    /// of matches of every type (`total`). One pass, so one type with many matches (tracks) can't
    /// crowd the others out of a page.
    ///
    /// The order is computed as columns first: FTS5's `bm25` can't be called inside a window.
    func selectPerType(limit: Int) -> (sql: String, arguments: StatementArguments) {
        let ranked = ranked
        let sql = """
            SELECT \(Self.itemColumns), r.total FROM (
                SELECT id, type, ROW_NUMBER() OVER (PARTITION BY type ORDER BY \(rankedOrder())) AS rn, COUNT(*) OVER () AS total
                FROM (\(ranked.sql))
            ) r JOIN item ON item.id = r.id WHERE r.rn <= ? ORDER BY r.type, r.rn
            """
        return (sql, StatementArguments(ranked.arguments + [limit]))
    }

    func count() -> (sql: String, arguments: StatementArguments) {
        ("SELECT COUNT(*) FROM item \(joins.joined(separator: " ")) \(whereClause)", StatementArguments(arguments))
    }

    private var whereClause: String {
        conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
    }

    private mutating func add(_ condition: String, _ values: [(any DatabaseValueConvertible)?] = []) {
        conditions.append(condition)
        arguments += values
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }

    // MARK: Search

    /// Words of three or more characters go through the trigram index (any column, including the
    /// summary). Shorter words, which trigrams can't match, must appear in a title or a name.
    private mutating func addSearch(_ filter: LibraryFilter) {
        guard let words = filter.searchWords else { return }
        joins.append("JOIN itemSearch ON itemSearch.rowid = item.id")
        let indexed = words.filter { $0.count >= 3 }
        if !indexed.isEmpty {
            add("itemSearch MATCH ?", [indexed.map(SearchText.phrase).joined(separator: " ")])
        }
        for word in words where word.count < 3 {
            add("instr(itemSearch.title || ' ' || itemSearch.originalTitle || ' ' || itemSearch.people, ?) > 0", [word])
        }
    }

    // MARK: Filters

    private mutating func addScope(_ filter: LibraryFilter) {
        if let only = filter.onlyItems {
            if only.isEmpty {
                add("0")
            } else {
                let sorted = only.sorted { ($0.serverID, $0.key) < ($1.serverID, $1.key) }
                add("(item.serverID, item.key) IN (VALUES \(Array(repeating: "(?, ?)", count: sorted.count).joined(separator: ", ")))",
                    sorted.flatMap { [$0.serverID, $0.key] as [(any DatabaseValueConvertible)?] })
            }
        }
        if !filter.servers.isEmpty {
            add("item.serverID IN (\(Self.placeholders(filter.servers.count)))", filter.servers.sorted())
        }
        if !filter.libraries.isEmpty || !filter.libraryTypes.isEmpty {
            joins.append("JOIN library ON library.id = item.libraryID")
        }
        if !filter.libraries.isEmpty {
            let refs = filter.libraries.sorted { ($0.serverID, $0.libraryID) < ($1.serverID, $1.libraryID) }
            add("(" + refs.map { _ in "(item.serverID = ? AND library.key = ?)" }.joined(separator: " OR ") + ")",
                refs.flatMap { [$0.serverID, $0.libraryID] })
        }
        if !filter.libraryTypes.isEmpty {
            add("library.type IN (\(Self.placeholders(filter.libraryTypes.count)))", filter.libraryTypes.map(\.rawValue).sorted())
        }
        if filter.types.isEmpty {
            add("item.type <> 'season'")
        } else {
            add("item.type IN (\(Self.placeholders(filter.types.count)))", filter.types.map(\.rawValue).sorted())
        }
    }

    /// Containers (shows, seasons, artists, albums) are judged by their leaf counts when they have them.
    private mutating func addWatch(_ watch: WatchFilter?) {
        switch watch {
        case nil: break
        case .unwatched:
            add("(CASE WHEN item.leafCount IS NOT NULL THEN coalesce(item.viewedLeafCount, 0) < item.leafCount ELSE coalesce(item.playCount, 0) = 0 END)")
        case .watched:
            add("(CASE WHEN item.leafCount IS NOT NULL THEN item.leafCount > 0 AND coalesce(item.viewedLeafCount, 0) >= item.leafCount ELSE coalesce(item.playCount, 0) > 0 END)")
        case .inProgress:
            add("(CASE WHEN item.leafCount IS NOT NULL THEN coalesce(item.viewedLeafCount, 0) > 0 AND item.viewedLeafCount < item.leafCount ELSE coalesce(item.resumePosition, 0) > 0 END)")
        }
    }

    private mutating func addRanges(_ filter: LibraryFilter) {
        if let years = filter.years { add("item.year BETWEEN ? AND ?", [years.lowerBound, years.upperBound]) }
        if let decade = filter.decade { add("item.year BETWEEN ? AND ?", [decade, decade + 9]) }
        if let runtime = filter.runtime { add("item.duration BETWEEN ? AND ?", [runtime.lowerBound, runtime.upperBound]) }
        if let after = filter.addedAfter { add("item.addedAt >= ?", [after]) }
        if let before = filter.addedBefore { add("item.addedAt < ?", [before]) }
        if let after = filter.playedAfter { add("item.lastPlayedAt >= ?", [after]) }
        if let before = filter.playedBefore { add("item.lastPlayedAt < ?", [before]) }
        if let plays = filter.minimumPlayCount { add("coalesce(item.playCount, 0) >= ?", [plays]) }
    }

    private mutating func addTags(_ filter: LibraryFilter) {
        if !filter.genres.isEmpty {
            add("EXISTS (SELECT 1 FROM itemGenre JOIN genre ON genre.id = itemGenre.genreID WHERE itemGenre.itemID = item.id AND genre.name IN (\(Self.placeholders(filter.genres.count))))",
                filter.genres.sorted())
        }
        if let person = filter.person {
            add("EXISTS (SELECT 1 FROM credit JOIN person ON person.id = credit.personID WHERE credit.itemID = item.id AND person.name = ?)", [person])
        }
    }

    /// One version must satisfy every media condition. Shows and seasons have no versions of their
    /// own, so they match through their episodes.
    private mutating func addMedia(_ filter: LibraryFilter) {
        var parts: [String] = []
        var values: [(any DatabaseValueConvertible)?] = []
        if !filter.resolutions.isEmpty {
            parts.append("v.resolution IN (\(Self.placeholders(filter.resolutions.count)))")
            values += filter.resolutions.map(\.rawValue).sorted()
        }
        if !filter.dynamicRanges.isEmpty {
            parts.append("v.dynamicRange IN (\(Self.placeholders(filter.dynamicRanges.count)))")
            values += filter.dynamicRanges.map(\.rawValue).sorted()
        }
        if !filter.audioCodecs.isEmpty {
            parts.append("v.audioCodec IN (\(Self.placeholders(filter.audioCodecs.count)))")
            values += filter.audioCodecs.map { $0.lowercased() }.sorted()
        }
        if filter.atmos { parts.append("v.isAtmos") }
        guard !parts.isEmpty else { return }
        let condition = parts.joined(separator: " AND ")
        add("""
            (EXISTS (SELECT 1 FROM mediaVersion v WHERE v.itemID = item.id AND \(condition))
             OR (item.type = 'show' AND EXISTS (SELECT 1 FROM item e JOIN mediaVersion v ON v.itemID = e.id
                 WHERE e.serverID = item.serverID AND e.grandparentKey = item.key AND \(condition)))
             OR (item.type = 'season' AND EXISTS (SELECT 1 FROM item e JOIN mediaVersion v ON v.itemID = e.id
                 WHERE e.serverID = item.serverID AND e.parentKey = item.key AND \(condition))))
            """, values + values + values)
    }

    // MARK: Order

    private mutating func addOrder(_ filter: LibraryFilter) {
        let direction = filter.sort.ascending ? "ASC" : "DESC"
        let column: String? = switch filter.sort.field {
        case .relevance, .title: nil
        case .year: "item.year"
        case .addedAt: "item.addedAt"
        case .releaseDate: "item.releaseDate"
        case .lastPlayedAt: "item.lastPlayedAt"
        case .audienceRating: "item.audienceRating"
        case .criticRating: "item.criticRating"
        case .duration: "item.duration"
        case .playCount: "coalesce(item.playCount, 0)"
        }
        if filter.sort.field == .relevance, let words = filter.searchWords {
            addRelevance(words)
        } else if let column {
            order += [("\(column) IS NULL", ""), (column, direction)]
        }
        order += [("item.sortKey", filter.sort.field == .title ? direction : "ASC"), ("item.id", "")]
    }

    /// Tiers: exact title or sort title ("matrix" is exactly "The Matrix", sort title "Matrix"), then
    /// title prefix, then words in the title, original title, people, anywhere.
    /// Title matches always beat original-title, people and summary matches: tiers first, then
    /// FTS5's bm25 score (weighted the same way) within a tier.
    private mutating func addRelevance(_ words: [String]) {
        let query = words.joined(separator: " ")
        let all: (String) -> String = { column in
            "(" + words.map { _ in "instr(\(column), ?) > 0" }.joined(separator: " AND ") + ")"
        }
        order.append(("""
            CASE WHEN itemSearch.title = ? OR item.sortKey = ? THEN 0
                 WHEN substr(itemSearch.title, 1, length(?)) = ? OR substr(item.sortKey, 1, length(?)) = ? THEN 1
                 WHEN \(all("itemSearch.title")) THEN 2
                 WHEN \(all("itemSearch.originalTitle")) THEN 3
                 WHEN \(all("itemSearch.people")) THEN 4
                 ELSE 5 END
            """, ""))
        orderArguments += [query, query, query, query, query, query] + words + words + words
        if words.contains(where: { $0.count >= 3 }) {
            order.append(("bm25(itemSearch, 10.0, 8.0, 4.0, 1.0)", ""))
        }
    }
}
