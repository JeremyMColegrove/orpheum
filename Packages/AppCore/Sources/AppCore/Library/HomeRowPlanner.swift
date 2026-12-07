import Foundation
import LibraryStore
import MediaCore

/// Picks Home's extra rows (below Continue Watching and Recently Added) from the library's
/// facts, Netflix-style: Because You Watched, collections, genre blends ("Crime Dramas"), genres and
/// genre families ("Historical & Period Movies"; tags are read through `GenreTaxonomy`),
/// decades and decade × genre ("1980s Action Movies"), countries and country × genre ("Korean
/// Thrillers"), studios and networks, people, acclaimed titles, new releases, Under 90 Minutes,
/// Dolby Vision, Watch It Again. With
/// `includesMusic` (off on Home, on for Listen's Home): Recently Added
/// Albums, album genres and decades, More from an artist, taking their turn among them.
///
/// A row only appears when it's worth a row (plenty of genres when there are
/// enough titles to fill them, never a mess of rows repeating the same movies):
/// - **Enough titles:** 6 (collections 3, a director 4, an actor 5, an artist's albums 4).
/// - **Not the whole library:** a grouping holding more than 70 % of the movies (or shows) is just
///   the library again.
/// - **New faces first:** within a row, titles shown up front least often so far come first (never
///   shown, then once…), keeping the row's own order otherwise (collections keep release order).
/// - **At least 20 % different from every row above** : at most 8 of its first 10 are
///   in the first 10 of any one row above, the fixed rows included.
/// - **No worn-out titles:** a title is up front (first 10) in at most 3 rows; a row whose first 10
///   would be mostly such titles is all repeats and is left out.
/// - **Rows scale with the library:** one row per 8 distinct titles and no other cap, so 10 titles
///   get at most one row and 10,000 titles can show every grouping that passes the rules above.
///
/// Which genres, collections and people get rows leans to what the user watches (titles played in
/// the last year), with a jitter that changes once a day: Home differs day to day but stays put
/// while the app is used. Pure: the same facts, day and seen titles give the same rows.
public struct HomeRowPlanner: Sendable {
    public struct PlannedRow: Sendable, Equatable {
        /// Stable across reloads of the same rows ("genre|movie|Comedy").
        public let id: String
        public let title: String
        public let items: [ItemID]
    }

    public enum Category: String, Sendable, CaseIterable {
        case becauseYouWatched, collection, blend, genre, decade, country, studio, person, acclaimed, newReleases, runtime,
             dolbyVision, watchAgain, music
    }

    static let minimumItems = 6
    static let minimumCollection = 3
    static let minimumPerson = 4
    static let maximumItems = 30
    /// A row's first titles: what's on screen without scrolling, and what freshness is judged on.
    static let visibleItems = 10
    static let titlesPerRow = 8
    static let broadShare = 0.7
    /// At most this share of a row's first titles may be in any one row above (the 20 % rule).
    static let maximumOverlap = 0.8
    /// How many rows a title may be up front in.
    static let maximumAppearances = 3

    /// The order categories take turns in. A category with nothing (left) to show is skipped.
    static let pattern: [Category] = [
        .becauseYouWatched, .genre, .collection, .blend, .music, .newReleases, .genre, .country, .becauseYouWatched,
        .collection, .decade, .music, .blend, .person, .acclaimed, .genre, .studio, .becauseYouWatched, .dolbyVision,
        .music, .collection, .country, .blend, .decade, .person, .genre, .runtime, .studio, .watchAgain, .music,
    ]

    let titles: [TitleFacts]
    let now: Date
    let day: Int
    /// Worked out once per title (planning compares titles many times over).
    private let genreSets: [ItemID: Set<String>]
    private let itemScores: [ItemID: Double]

    /// `facts` straight from the cache (copies on two servers are merged here). Without
    /// `includesMusic`, albums are left out altogether (rows, budget and collections).
    public init(facts: [TitleFacts], now: Date, includesMusic: Bool = false, calendar: Calendar = .current) {
        let titles = Self.merge(includesMusic ? facts : facts.filter { $0.type != .album }).map { fact in
            var fact = fact
            fact.genres = GenreTaxonomy.canonical(fact.genres)
            return fact
        }
        let day = calendar.dateComponents([.day], from: Date(timeIntervalSinceReferenceDate: 0), to: now).day ?? 0
        self.titles = titles
        self.now = now
        self.day = day
        genreSets = Dictionary(titles.map { ($0.id, Set($0.genres.map { $0.lowercased() })) }, uniquingKeysWith: { a, _ in a })
        // Unwatched before watched, then rating, and a little of today's jitter.
        itemScores = Dictionary(titles.map { title in
            (title.id, (title.isWatched ? -10 : 0) + Self.rating(title) + Self.jitter("item|\(title.id)", day: day) * 1.5)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// The rows to add, in order. `shown` holds the titles of the rows above, first ones first.
    public func plan(shown: [[ItemID]] = []) -> [PlannedRow] {
        let budget = titles.count / Self.titlesPerRow
        guard budget > 0 else { return [] }
        var queues = Dictionary(grouping: candidates(), by: \.category).mapValues { $0.sorted { $0.priority > $1.priority } }
        var state = PickState(above: shown.map { Array($0.prefix(Self.visibleItems)) })
        var rows: [PlannedRow] = []
        var usedIDs = Set<String>()
        var progress = true
        while rows.count < budget, progress {
            progress = false
            for category in Self.pattern where rows.count < budget {
                // A candidate turned down stays down: rows above only grow.
                while var queue = queues[category], !queue.isEmpty {
                    let candidate = queue.removeFirst()
                    queues[category] = queue
                    guard !usedIDs.contains(candidate.id), let items = state.accept(candidate) else { continue }
                    rows.append(PlannedRow(id: candidate.id, title: candidate.title, items: items))
                    usedIDs.insert(candidate.id)
                    progress = true
                    break
                }
            }
        }
        return rows
    }

    // MARK: Candidates

    struct Candidate {
        let id: String
        let category: Category
        let title: String
        let priority: Double
        let items: [ItemID]
        /// Collections: keep the release order instead of putting new faces first.
        var keepsOrder = false
    }

    /// The rows picked so far, as the rules need them.
    struct PickState {
        /// Each row above's first titles.
        private var visibleRows: [Set<ItemID>] = []
        /// Rows above whose first titles include the title (indices into `visibleRows`).
        private var rowsShowing: [ItemID: [Int]] = [:]

        init(above: [[ItemID]]) {
            for row in above { add(row) }
        }

        func appearances(_ id: ItemID) -> Int { rowsShowing[id]?.count ?? 0 }

        /// The row's titles, new faces first, or nil when the rules leave it out.
        mutating func accept(_ candidate: Candidate) -> [ItemID]? {
            let items = candidate.keepsOrder ? candidate.items : orderedByFreshness(candidate.items)
            let visible = Array(items.prefix(HomeRowPlanner.visibleItems))
            guard !visible.isEmpty else { return nil }
            // No worn-out titles: most of the front must still have room to appear.
            let worn = visible.filter { appearances($0) >= HomeRowPlanner.maximumAppearances }.count
            guard worn * 2 < visible.count else { return nil }
            // The 20 % rule, against each row above.
            var shared: [Int: Int] = [:]
            for id in visible { for row in rowsShowing[id] ?? [] { shared[row, default: 0] += 1 } }
            let limit = Double(visible.count) * HomeRowPlanner.maximumOverlap
            guard shared.values.allSatisfy({ Double($0) <= limit }) else { return nil }
            add(visible)
            return items
        }

        /// Stable: within the same count, the row's own order.
        private func orderedByFreshness(_ items: [ItemID]) -> [ItemID] {
            items.enumerated().sorted { (appearances($0.element), $0.offset) < (appearances($1.element), $1.offset) }.map(\.element)
        }

        private mutating func add(_ row: [ItemID]) {
            let index = visibleRows.count
            visibleRows.append(Set(row))
            for id in Set(row) { rowsShowing[id, default: []].append(index) }
        }
    }

    func candidates() -> [Candidate] {
        var result: [Candidate] = []
        let affinity = Affinity(titles: titles, now: now)
        for type in [ItemType.movie, .show] {
            let pool = titles.filter { $0.type == type }
            guard !pool.isEmpty else { continue }
            result += genreRows(pool, type: type, affinity: affinity)
            result += familyRows(pool, type: type, affinity: affinity)
            result += blendRows(pool, type: type, affinity: affinity)
            result += becauseYouWatched(pool)
            result += acclaimed(pool, type: type)
            result += watchAgain(pool, type: type)
            result += decadeRows(pool, type: type, affinity: affinity)
            result += countryRows(pool, type: type, affinity: affinity)
            result += studioRows(pool, type: type, affinity: affinity)
            if type == .movie {
                result += newReleases(pool)
                result += dolbyVision(pool)
                result += shortMovies(pool)
            }
        }
        result += musicRows(titles.filter { $0.type == .album }, affinity: affinity)
        result += collectionRows(affinity: affinity)
        result += personRows(affinity: affinity)
        return result
    }

    /// Recently Added Albums (always the first music row), album genres, decades, and artists with
    /// 4+ albums. Albums open their page.
    private func musicRows(_ albums: [TitleFacts], affinity: Affinity) -> [Candidate] {
        guard !albums.isEmpty else { return [] }
        var result: [Candidate] = []
        if albums.count >= Self.minimumItems {
            let recent = albums.sorted { ($0.addedAt ?? .distantPast) > ($1.addedAt ?? .distantPast) }.prefix(Self.maximumItems).map(\.id)
            result.append(Candidate(id: "music|recent", category: .music, title: "Recently Added Albums", priority: 100, items: recent))
        }
        let byGenre = Dictionary(grouping: albums.flatMap { album in album.genres.map { ($0, album) } }, by: \.0)
        for (genre, entries) in byGenre {
            let members = entries.map(\.1)
            guard members.count >= Self.minimumItems, !isBroad(members.count, of: albums.count) else { continue }
            let id = "music|genre|\(genre.lowercased())"
            result.append(Candidate(id: id, category: .music, title: HomeRowNames.genre(genre, type: .album),
                                    priority: affinity.genre(genre) * 3 + log(Double(members.count)) + jitter(id), items: ranked(members)))
        }
        let byDecade = Dictionary(grouping: albums.filter { $0.year != nil }) { $0.year! / 10 * 10 }
        for (decade, members) in byDecade where members.count >= Self.minimumItems && !isBroad(members.count, of: albums.count) {
            let id = "music|decade|\(decade)"
            result.append(Candidate(id: id, category: .music, title: "\(decade)s Albums",
                                    priority: log(Double(members.count)) + jitter(id) - 0.5, items: ranked(members)))
        }
        let byArtist = Dictionary(grouping: albums.filter { $0.artist != nil }, by: { $0.artist! })
        for (artist, members) in byArtist where members.count >= Self.minimumPerson && !isBroad(members.count, of: albums.count) {
            let id = "music|artist|\(artist.lowercased())"
            result.append(Candidate(id: id, category: .music, title: "More from \(artist)",
                                    priority: log(Double(members.count)) + jitter(id) - 0.5,
                                    items: members.sorted { ($0.year ?? 0) > ($1.year ?? 0) }.prefix(Self.maximumItems).map(\.id)))
        }
        return result
    }

    private func genreRows(_ pool: [TitleFacts], type: ItemType, affinity: Affinity) -> [Candidate] {
        return Self.groups(pool) { $0.genres }.compactMap { genre, indices in
            guard indices.count >= Self.minimumItems, !isBroad(indices.count, of: pool.count) else { return nil }
            let members = indices.map { pool[$0] }
            return Candidate(id: "genre|\(type.rawValue)|\(genre)", category: .genre, title: HomeRowNames.genre(genre, type: type),
                             priority: affinity.genre(genre) * 3 + log(Double(members.count)) + jitter("genre|\(type.rawValue)|\(genre)"),
                             items: ranked(members))
        }
    }

    /// A family's row, when it holds clearly more than its biggest member genre (else that genre's
    /// row is the same row). Slightly ahead of single genres: it's the broader, friendlier category.
    private func familyRows(_ pool: [TitleFacts], type: ItemType, affinity: Affinity) -> [Candidate] {
        let poolGenres = pool.map { genreSets[$0.id] ?? [] }
        var genreCounts: [String: Int] = [:]
        for genres in poolGenres { for genre in genres { genreCounts[genre, default: 0] += 1 } }
        return GenreTaxonomy.families.compactMap { family in
            let members = pool.indices.filter { !family.members.isDisjoint(with: poolGenres[$0]) }.map { pool[$0] }
            let biggest = family.members.map { genreCounts[$0] ?? 0 }.max() ?? 0
            guard members.count >= Self.minimumItems, Double(members.count) >= Double(biggest) * GenreTaxonomy.familyGain,
                  !isBroad(members.count, of: pool.count) else { return nil }
            let id = "family|\(type.rawValue)|\(family.id)"
            return Candidate(id: id, category: .genre, title: type == .show ? family.shows : family.movies,
                             priority: family.members.map(affinity.genre).reduce(0, +) * 3 + log(Double(members.count)) + jitter(id) + 0.5,
                             items: ranked(members))
        }
    }

    private func blendRows(_ pool: [TitleFacts], type: ItemType, affinity: Affinity) -> [Candidate] {
        let poolGenres = pool.map { genreSets[$0.id] ?? [] }
        return HomeRowNames.blends.compactMap { blend in
            guard let title = HomeRowNames.blendTitle(blend, type: type) else { return nil }
            let wanted = Set(blend.genres.map { $0.lowercased() })
            let members = pool.indices.filter { wanted.isSubset(of: poolGenres[$0]) }.map { pool[$0] }
            guard members.count >= Self.minimumItems, !isBroad(members.count, of: pool.count) else { return nil }
            let id = "blend|\(type.rawValue)|\(blend.genres.joined(separator: "+"))"
            return Candidate(id: id, category: .blend, title: title,
                             priority: blend.genres.map(affinity.genre).reduce(0, +) * 2 + log(Double(members.count)) + jitter(id),
                             items: ranked(members))
        }
    }

    /// Titles played in the last 60 days, most recent first (3, or one per 400 titles up to 10);
    /// for each, the unwatched titles most like it (shared collection, director, cast, genres, decade).
    private func becauseYouWatched(_ pool: [TitleFacts]) -> [Candidate] {
        let since = now.addingTimeInterval(-60 * 24 * 3600)
        let anchors = pool.filter { ($0.lastPlayedAt ?? .distantPast) >= since }
            .sorted { $0.lastPlayedAt! > $1.lastPlayedAt! }
            .prefix(min(10, max(3, titles.count / 400)))
        return anchors.enumerated().compactMap { index, anchor in
            let like = Likeness(anchor, genres: genreSets[anchor.id] ?? [])
            let scored = pool.compactMap { other -> (TitleFacts, Double)? in
                guard other.id != anchor.id, !other.isWatched else { return nil }
                let score = like.score(other, genres: genreSets[other.id] ?? [])
                return score >= 3 ? (other, score) : nil
            }
            guard scored.count >= Self.minimumItems else { return nil }
            let items = scored.sorted { ($0.1, Self.rating($0.0)) > ($1.1, Self.rating($1.0)) }.prefix(Self.maximumItems).map(\.0.id)
            return Candidate(id: "because|\(anchor.id)", category: .becauseYouWatched, title: "Because You Watched \(anchor.title)",
                             priority: 10 - Double(index), items: items)
        }
    }

    /// How alike a title is to the anchor: shared collection 5, director 3, each shared cast member 1
    /// (at most 3), each shared genre 1.5, same decade 0.5. Rows need 3 or more.
    struct Likeness {
        let genres: Set<String>, collections: Set<String>, directors: Set<String>, cast: Set<String>
        let decade: Int?

        init(_ anchor: TitleFacts, genres: Set<String>) {
            self.genres = genres
            collections = Set(anchor.collections)
            directors = Set(anchor.directors)
            cast = Set(anchor.cast)
            decade = anchor.year.map { $0 / 10 }
        }

        func score(_ other: TitleFacts, genres otherGenres: Set<String>) -> Double {
            var shared = 0
            for genre in otherGenres where genres.contains(genre) { shared += 1 }
            var score = Double(shared) * 1.5
            if other.collections.contains(where: collections.contains) { score += 5 }
            if other.directors.contains(where: directors.contains) { score += 3 }
            var sharedCast = 0
            for name in other.cast where cast.contains(name) { sharedCast += 1 }
            score += Double(min(3, sharedCast))
            if let decade, other.year.map({ $0 / 10 }) == decade { score += 0.5 }
            return score
        }
    }

    private func collectionRows(affinity: Affinity) -> [Candidate] {
        let byCollection = Self.groups(titles) { $0.collections }
        let typeCounts = Dictionary(titles.map { ($0.type, 1) }, uniquingKeysWith: +)
        return byCollection.compactMap { name, indices in
            let members = indices.map { titles[$0] }
            let sameType = typeCounts[members[0].type] ?? 0
            guard members.count >= Self.minimumCollection, !isBroad(members.count, of: sameType) else { return nil }
            let watched = members.filter(\.isWatched).count
            // A collection the user has started (some watched, some not) comes first.
            let started = watched > 0 && watched < members.count ? 4.0 : 0
            let items = members.sorted { ($0.year ?? .max, $0.title) < ($1.year ?? .max, $1.title) }.prefix(Self.maximumItems).map(\.id)
            return Candidate(id: "collection|\(name.lowercased())", category: .collection, title: name,
                             priority: started + log(Double(members.count)) + jitter("collection|\(name)"),
                             items: items, keepsOrder: true)
        }
    }

    /// Directors with 4+ titles, actors with 5+; at most the top ones get rows (the pattern has two slots).
    private func personRows(affinity: Affinity) -> [Candidate] {
        func rows(_ people: KeyPath<TitleFacts, [String]>, minimum: Int, prefix: String, title: (String) -> String) -> [Candidate] {
            return Self.groups(titles, { $0[keyPath: people] }).compactMap { name, indices in
                guard indices.count >= minimum else { return nil }
                let members = indices.map { titles[$0] }
                let id = "\(prefix)|\(name.lowercased())"
                return Candidate(id: id, category: .person, title: title(name),
                                 priority: affinity.person(name) * 3 + log(Double(members.count)) + jitter(id),
                                 items: members.sorted { ($0.year ?? 0) > ($1.year ?? 0) }.prefix(Self.maximumItems).map(\.id))
            }
        }
        return rows(\.directors, minimum: Self.minimumPerson, prefix: "director", title: { "Directed by \($0)" })
            + rows(\.cast, minimum: Self.minimumPerson + 1, prefix: "actor", title: { "Starring \($0)" })
    }

    /// Decades (1970s on; Classic before), and each decade with each genre ("1980s Action Movies").
    /// This decade is left out (New Releases and Recently Added cover it).
    private func decadeRows(_ pool: [TitleFacts], type: ItemType, affinity: Affinity) -> [Candidate] {
        let thisDecade = Calendar(identifier: .gregorian).component(.year, from: now) / 10 * 10
        func decade(_ title: TitleFacts) -> Int? {
            guard let year = title.year else { return nil }
            let decade = year < 1970 ? 0 : year / 10 * 10
            return decade == thisDecade ? nil : decade
        }
        func label(_ decade: Int) -> String { decade == 0 ? "Classic" : "\(decade)s" }
        var result: [Candidate] = []
        let byDecade = Dictionary(grouping: pool.compactMap { title in decade(title).map { ($0, title) } }, by: \.0)
        for (decade, entries) in byDecade {
            let members = entries.map(\.1)
            guard members.count >= Self.minimumItems, !isBroad(members.count, of: pool.count) else { continue }
            let id = "decade|\(type.rawValue)|\(decade)"
            result.append(Candidate(id: id, category: .decade, title: "\(label(decade)) \(type == .show ? "TV" : "Movies")",
                                    priority: log(Double(members.count)) + jitter(id) * 2, items: ranked(members)))
        }
        result += groupedRows(pool, type: type, category: .decade, prefix: "decadeGenre",
                              keys: { title in decade(title).map { decade in title.genres.map { "\(decade)|\($0)" } } ?? [] }) { key in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let genre = parts[1]
            return (title: "\(label(Int(parts[0]) ?? 0)) \(HomeRowNames.genre(genre, type: type))",
                    priority: affinity.genre(genre) * 2 - 0.5)
        }
        return result
    }

    /// Countries ("British Movies", "Korean TV") and country × genre ("Korean Thrillers"). The
    /// library's main country is usually broad (left out), and its genre rows match plain genres
    /// (left out by the 20 % rule).
    private func countryRows(_ pool: [TitleFacts], type: ItemType, affinity: Affinity) -> [Candidate] {
        groupedRows(pool, type: type, category: .country, prefix: "country", keys: { $0.countries }) { country in
            (title: HomeRowNames.country(country, type: type), priority: 0)
        }
        + groupedRows(pool, type: type, category: .country, prefix: "countryGenre",
                      keys: { title in title.countries.flatMap { country in title.genres.map { "\(country)|\($0)" } } }) { key in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            return (title: HomeRowNames.country(parts[0], genre: parts[1], type: type), priority: affinity.genre(parts[1]) * 2 - 0.3)
        }
    }

    /// A studio's films ("From A24") or a network's shows ("From HBO").
    private func studioRows(_ pool: [TitleFacts], type: ItemType, affinity: Affinity) -> [Candidate] {
        groupedRows(pool, type: type, category: .studio, prefix: "studio", keys: { $0.studio.map { [$0] } ?? [] }) { studio in
            (title: "From \(studio)", priority: 0)
        }
    }

    /// One candidate per key holding enough titles (not broad), ranked, named by `name`.
    private func groupedRows(_ pool: [TitleFacts], type: ItemType, category: Category, prefix: String,
                             keys: (TitleFacts) -> [String], name: (String) -> (title: String, priority: Double)) -> [Candidate] {
        return Self.groups(pool, keys).compactMap { key, indices in
            guard indices.count >= Self.minimumItems, !isBroad(indices.count, of: pool.count) else { return nil }
            let members = indices.map { pool[$0] }
            let id = "\(prefix)|\(type.rawValue)|\(key.lowercased())"
            let named = name(key)
            return Candidate(id: id, category: category, title: named.title,
                             priority: named.priority + log(Double(members.count)) + jitter(id) * 2, items: ranked(members))
        }
    }

    private func shortMovies(_ pool: [TitleFacts]) -> [Candidate] {
        let members = pool.filter { ($0.duration ?? .infinity) <= 90 * 60 && ($0.duration ?? 0) >= 40 * 60 }
        guard members.count >= Self.minimumItems, !isBroad(members.count, of: pool.count) else { return [] }
        return [Candidate(id: "runtime|short", category: .runtime, title: "Under 90 Minutes", priority: 1, items: ranked(members))]
    }

    private func newReleases(_ pool: [TitleFacts]) -> [Candidate] {
        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        let members = pool.filter { ($0.year ?? 0) >= year - 1 }
        guard members.count >= Self.minimumItems, !isBroad(members.count, of: pool.count) else { return [] }
        return [Candidate(id: "new|movie", category: .newReleases, title: "New Releases", priority: 1,
                          items: members.sorted { ($0.isWatched ? 1 : 0, -($0.year ?? 0), -Self.rating($0)) < ($1.isWatched ? 1 : 0, -($1.year ?? 0), -Self.rating($1)) }
                              .prefix(Self.maximumItems).map(\.id))]
    }

    private func acclaimed(_ pool: [TitleFacts], type: ItemType) -> [Candidate] {
        let members = pool.filter { ($0.criticRating ?? 0) >= 8.5 || ($0.audienceRating ?? 0) >= 8 }
        guard members.count >= Self.minimumItems, !isBroad(members.count, of: pool.count) else { return [] }
        return [Candidate(id: "acclaimed|\(type.rawValue)", category: .acclaimed,
                          title: type == .show ? "Critically Acclaimed Shows" : "Critically Acclaimed Movies",
                          priority: type == .movie ? 1 : 0.5, items: ranked(members))]
    }

    private func dolbyVision(_ pool: [TitleFacts]) -> [Candidate] {
        let members = pool.filter(\.hasDolbyVision)
        guard members.count >= Self.minimumItems, !isBroad(members.count, of: pool.count) else { return [] }
        return [Candidate(id: "dolbyVision|movie", category: .dolbyVision, title: "In Dolby Vision", priority: 1, items: ranked(members))]
    }

    /// Titles finished more than a month ago, most played (then most recent) first.
    private func watchAgain(_ pool: [TitleFacts], type: ItemType) -> [Candidate] {
        let before = now.addingTimeInterval(-30 * 24 * 3600)
        let members = pool.filter { $0.isWatched && ($0.lastPlayedAt ?? .distantPast) < before }
        guard members.count >= Self.minimumItems else { return [] }
        return [Candidate(id: "again|\(type.rawValue)", category: .watchAgain, title: "Watch It Again",
                          priority: type == .movie ? 1 : 0.5,
                          items: members.sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }.prefix(Self.maximumItems).map(\.id))]
    }

    // MARK: Helpers

    /// The best `maximumItems` by `itemScores`, best first. A big genre has thousands of titles, so
    /// this keeps a short sorted list instead of sorting them all.
    private func ranked(_ members: [TitleFacts]) -> [ItemID] {
        Self.top(members.lazy.map { ($0.id, itemScores[$0.id] ?? 0) }, count: Self.maximumItems)
    }

    /// The `count` highest-scored IDs, highest first (ties: first seen first).
    static func top(_ scored: some Sequence<(ItemID, Double)>, count: Int) -> [ItemID] {
        var best: [(ItemID, Double)] = []
        best.reserveCapacity(count + 1)
        for entry in scored {
            if best.count == count, let last = best.last, entry.1 <= last.1 { continue }
            // Binary search for the first score lower than this one.
            var low = 0, high = best.count
            while low < high {
                let mid = (low + high) / 2
                if best[mid].1 >= entry.1 { low = mid + 1 } else { high = mid }
            }
            best.insert(entry, at: low)
            if best.count > count { best.removeLast() }
        }
        return best.map(\.0)
    }

    /// Positions in `titles` by key (each title once per key; empty keys left out). Grouping
    /// positions, not facts, avoids copying every title into each of its groups.
    static func groups(_ titles: [TitleFacts], _ keys: (TitleFacts) -> [String]) -> [String: [Int]] {
        var groups: [String: [Int]] = [:]
        for (index, title) in titles.enumerated() {
            let titleKeys = keys(title)
            for (position, key) in titleKeys.enumerated() where !key.isEmpty && !titleKeys[..<position].contains(key) {
                groups[key, default: []].append(index)
            }
        }
        return groups
    }

    static func rating(_ title: TitleFacts) -> Double {
        title.audienceRating ?? title.criticRating ?? 6
    }

    private func isBroad(_ count: Int, of total: Int) -> Bool {
        total >= 12 && Double(count) > Double(total) * Self.broadShare
    }

    /// 0..<1, the same all day for the same key (FNV-1a: Swift's `Hasher` changes every launch).
    func jitter(_ key: String) -> Double { Self.jitter(key, day: day) }

    static func jitter(_ key: String, day: Int) -> Double {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(day)|\(key)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return Double(hash % 10_000) / 10_000
    }

    /// The same title on two servers (a shared catalogue ID) is one title: the copy listed first wins,
    /// with the other's watch state.
    static func merge(_ facts: [TitleFacts]) -> [TitleFacts] {
        var keyOwner: [String: Int] = [:]
        var merged: [TitleFacts] = []
        for fact in facts {
            let keys = fact.externalIDs.map { "\(fact.type.rawValue)|\($0)" }
            if let index = keys.lazy.compactMap({ keyOwner[$0] }).first {
                merged[index].isWatched = merged[index].isWatched || fact.isWatched
                merged[index].lastPlayedAt = max(merged[index].lastPlayedAt ?? .distantPast, fact.lastPlayedAt ?? .distantPast)
                if merged[index].lastPlayedAt == .distantPast { merged[index].lastPlayedAt = nil }
                merged[index].hasDolbyVision = merged[index].hasDolbyVision || fact.hasDolbyVision
                for key in keys { keyOwner[key] = index }
                continue
            }
            for key in keys { keyOwner[key] = merged.count }
            merged.append(fact)
        }
        return merged
    }
}

/// What the user watches: genres and people of titles played in the last year, as shares (0...1).
struct Affinity {
    private var genres: [String: Double] = [:]
    private var people: [String: Double] = [:]

    init(titles: [TitleFacts], now: Date) {
        let since = now.addingTimeInterval(-365 * 24 * 3600)
        let played = titles.filter { ($0.lastPlayedAt ?? .distantPast) >= since }
        guard !played.isEmpty else { return }
        let total = Double(played.count)
        for title in played {
            for genre in title.genres { genres[genre.lowercased(), default: 0] += 1 / total }
            for person in title.directors + title.cast.prefix(3) { people[person.lowercased(), default: 0] += 1 / total }
        }
    }

    func genre(_ name: String) -> Double { genres[name.lowercased()] ?? 0 }
    func person(_ name: String) -> Double { people[name.lowercased()] ?? 0 }
}

/// Row titles: genre names as people say them ("Comedies", "TV Dramas") and the named genre blends.
enum HomeRowNames {
    struct Blend {
        let genres: [String]
        let movies: String
        let shows: String?
    }

    /// Two genres together that make a category of their own, in `GenreTaxonomy`'s canonical names.
    static let blends: [Blend] = [
        Blend(genres: ["Romance", "Comedy"], movies: "Romantic Comedies", shows: "Romantic Comedy Series"),
        Blend(genres: ["Action", "Comedy"], movies: "Action Comedies", shows: nil),
        Blend(genres: ["Action", "Thriller"], movies: "Action Thrillers", shows: nil),
        Blend(genres: ["Action", "Science Fiction"], movies: "Sci-Fi Action", shows: "Sci-Fi Action Series"),
        Blend(genres: ["Adventure", "Fantasy"], movies: "Fantasy Adventures", shows: nil),
        Blend(genres: ["Adventure", "Science Fiction"], movies: "Sci-Fi Adventures", shows: nil),
        Blend(genres: ["Crime", "Drama"], movies: "Crime Dramas", shows: "Crime TV Dramas"),
        Blend(genres: ["Crime", "Thriller"], movies: "Crime Thrillers", shows: nil),
        Blend(genres: ["Crime", "Comedy"], movies: "Crime Comedies", shows: nil),
        Blend(genres: ["Crime", "Documentary"], movies: "True Crime", shows: "True Crime Series"),
        Blend(genres: ["Science Fiction", "Thriller"], movies: "Sci-Fi Thrillers", shows: nil),
        Blend(genres: ["Mystery", "Thriller"], movies: "Mysteries & Thrillers", shows: "Mystery & Suspense Series"),
        Blend(genres: ["Horror", "Thriller"], movies: "Horror Thrillers", shows: nil),
        Blend(genres: ["Horror", "Comedy"], movies: "Horror Comedies", shows: nil),
        Blend(genres: ["Drama", "Romance"], movies: "Romantic Dramas", shows: nil),
        Blend(genres: ["Comedy", "Drama"], movies: "Dramedies", shows: "Dramedy Series"),
        Blend(genres: ["Drama", "History"], movies: "Historical Dramas", shows: "Period Dramas"),
        Blend(genres: ["Drama", "War"], movies: "War Dramas", shows: nil),
        Blend(genres: ["Animation", "Family"], movies: "Animated Family Movies", shows: "Animated Family Series"),
        Blend(genres: ["Comedy", "Family"], movies: "Family Comedies", shows: "Family Sitcoms"),
        Blend(genres: ["Documentary", "History"], movies: "History Documentaries", shows: "History Docuseries"),
        Blend(genres: ["Documentary", "Music"], movies: "Music Documentaries", shows: nil),
        Blend(genres: ["Science Fiction", "Drama"], movies: "Sci-Fi Dramas", shows: "Sci-Fi TV Dramas"),
        Blend(genres: ["Action", "Fantasy"], movies: "Fantasy Action", shows: "Fantasy Action Series"),
        Blend(genres: ["Animation", "Comedy"], movies: "Animated Comedies", shows: "Animated Comedy Series"),
    ]

    /// Nil for shows when the blend has no TV name (not every blend is a TV category).
    static func blendTitle(_ blend: Blend, type: ItemType) -> String? {
        type == .show ? blend.shows : blend.movies
    }

    private static let moviePlurals: [String: String] = [
        "comedy": "Comedies", "drama": "Dramas", "thriller": "Thrillers", "western": "Westerns",
        "documentary": "Documentaries", "mystery": "Mysteries", "musical": "Musicals", "romance": "Romance Movies",
        "animation": "Animated Movies", "science fiction": "Sci-Fi Movies", "war": "War Movies", "history": "Historical Movies",
        "biography": "Biopics", "kids": "Movies for Kids", "sport": "Sports Movies", "superhero": "Superhero Movies",
    ]
    private static let showNames: [String: String] = [
        "comedy": "TV Comedies", "drama": "TV Dramas", "thriller": "TV Thrillers", "documentary": "Docuseries",
        "mystery": "TV Mysteries", "animation": "Animated Series", "reality": "Reality TV", "kids": "Kids' TV",
        "science fiction": "Sci-Fi Series", "crime": "Crime Series", "politics": "Political Series",
        "history": "Historical Series", "talk": "Talk Shows", "soap": "Soaps", "news": "News", "sport": "Sports Series",
    ]

    private static let albumNames: [String: String] = [
        "soundtrack": "Soundtracks", "pop/rock": "Pop & Rock", "stage & screen": "Stage & Screen",
        "classical": "Classical Albums", "holiday": "Holiday Music",
    ]

    /// Adjectives for production countries as Plex/TMDB name them.
    static let countryAdjectives: [String: String] = [
        "united states of america": "American", "united states": "American", "usa": "American",
        "united kingdom": "British", "uk": "British", "great britain": "British", "england": "British",
        "france": "French", "germany": "German", "italy": "Italian", "spain": "Spanish", "japan": "Japanese",
        "south korea": "Korean", "korea": "Korean", "korea, republic of": "Korean", "china": "Chinese",
        "hong kong": "Hong Kong", "taiwan": "Taiwanese", "india": "Indian", "canada": "Canadian",
        "australia": "Australian", "new zealand": "New Zealand", "ireland": "Irish", "mexico": "Mexican",
        "brazil": "Brazilian", "argentina": "Argentine", "sweden": "Swedish", "denmark": "Danish",
        "norway": "Norwegian", "finland": "Finnish", "iceland": "Icelandic", "netherlands": "Dutch",
        "belgium": "Belgian", "switzerland": "Swiss", "austria": "Austrian", "poland": "Polish",
        "russia": "Russian", "turkey": "Turkish", "greece": "Greek", "portugal": "Portuguese",
        "czech republic": "Czech", "hungary": "Hungarian", "israel": "Israeli", "iran": "Iranian",
        "thailand": "Thai", "indonesia": "Indonesian", "philippines": "Filipino", "south africa": "South African",
        "nigeria": "Nigerian", "egypt": "Egyptian", "colombia": "Colombian", "chile": "Chilean",
    ]

    static func country(_ name: String, type: ItemType) -> String {
        if let adjective = countryAdjectives[name.lowercased()] { return "\(adjective) \(type == .show ? "TV" : "Movies")" }
        return "\(type == .show ? "TV" : "Movies") from \(name)"
    }

    /// "Korean Thrillers", "British TV Comedies"; "Thrillers from Peru" without an adjective.
    static func country(_ name: String, genre: String, type: ItemType) -> String {
        let genreName = Self.genre(genre, type: type)
        if let adjective = countryAdjectives[name.lowercased()] { return "\(adjective) \(genreName)" }
        return "\(genreName) from \(name)"
    }

    static func genre(_ name: String, type: ItemType) -> String {
        let key = name.lowercased()
        if type == .album { return albumNames[key] ?? "\(name) Albums" }
        if type == .show { return showNames[key] ?? "\(name) Series" }
        return moviePlurals[key] ?? "\(name) Movies"
    }
}
