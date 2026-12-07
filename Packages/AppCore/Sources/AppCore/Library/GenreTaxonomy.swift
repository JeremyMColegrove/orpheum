import Foundation

/// Genre tags as people think of them, for Home's rows (titles with similar
/// genres belong in the same row, whatever their tags say).
///
/// Two layers:
/// - **Synonyms:** each tag becomes one or more canonical genres, so agents and libraries that name
///   genres differently ("Sci-Fi", "Science Fiction", TV's combined "Sci-Fi & Fantasy") meet in one
///   row. Tags not in the table are kept as they are; tags that aren't genres ("TV Movie") go.
/// - **Families:** broader rows over several canonical genres (Historical & Period = History, War,
///   Western). A family gets a row only when it holds clearly more than its biggest member genre;
///   otherwise that genre's own row says the same thing.
///
/// Fixed tables, so rows are predictable and testable. Grouping by what a title is about rather
/// than its tags (on-device sentence embeddings over summaries) is a later step.
enum GenreTaxonomy {
    struct Family: Sendable {
        let id: String
        /// Canonical genres, lowercased.
        let members: Set<String>
        let movies: String
        let shows: String
    }

    /// Lowercased tag → canonical genres. Keys are compared after lowercasing and trimming.
    static let synonyms: [String: [String]] = [
        "sci-fi": ["Science Fiction"], "scifi": ["Science Fiction"], "science-fiction": ["Science Fiction"],
        "sci-fi & fantasy": ["Science Fiction", "Fantasy"], "science fiction & fantasy": ["Science Fiction", "Fantasy"],
        "action & adventure": ["Action", "Adventure"], "action/adventure": ["Action", "Adventure"],
        "war & politics": ["War", "Politics"], "war & military": ["War"], "military": ["War"],
        "suspense": ["Thriller"], "mystery & suspense": ["Mystery", "Thriller"], "mystery & thriller": ["Mystery", "Thriller"],
        "historical": ["History"], "period": ["History"], "period piece": ["History"], "period drama": ["History", "Drama"],
        "costume drama": ["History", "Drama"], "biopic": ["Biography"], "biographical": ["Biography"],
        "children": ["Kids"], "children's": ["Kids"], "kids & family": ["Kids", "Family"],
        "romantic comedy": ["Romance", "Comedy"], "rom-com": ["Romance", "Comedy"], "romcom": ["Romance", "Comedy"],
        "film-noir": ["Crime"], "film noir": ["Crime"], "neo-noir": ["Crime"],
        "docuseries": ["Documentary"], "documentaries": ["Documentary"],
        "sports": ["Sport"], "sport": ["Sport"], "reality-tv": ["Reality"], "reality tv": ["Reality"],
        "talk show": ["Talk"], "anime": ["Animation", "Anime"], "martial arts": ["Action", "Martial Arts"],
        "superhero": ["Action", "Superhero"], "disaster": ["Action", "Disaster"], "spy": ["Thriller", "Spy"],
        "tv movie": [], "mini-series": [], "miniseries": [], "short": [],
    ]

    static let families: [Family] = [
        Family(id: "historical", members: ["history", "war", "western"],
               movies: "Historical & Period Movies", shows: "Historical & Period Series"),
        Family(id: "scifiFantasy", members: ["science fiction", "fantasy"], movies: "Sci-Fi & Fantasy", shows: "Sci-Fi & Fantasy Series"),
        Family(id: "actionAdventure", members: ["action", "adventure", "martial arts", "superhero", "disaster"],
               movies: "Action & Adventure", shows: "Action & Adventure Series"),
        Family(id: "thrillersMysteries", members: ["thriller", "mystery", "spy"], movies: "Thrillers & Mysteries",
               shows: "Mystery & Suspense Series"),
        Family(id: "familyKids", members: ["family", "kids"], movies: "Family Movies", shows: "Kids & Family TV"),
        Family(id: "trueStories", members: ["documentary", "biography"], movies: "True Stories", shows: "True Stories"),
        Family(id: "music", members: ["music", "musical"], movies: "Music & Musicals", shows: "Music Series"),
    ]

    /// A family's row must hold at least this many times its biggest member genre's titles.
    static let familyGain = 1.2

    /// The canonical genres for a title's tags, in tag order, without repeats (compared ignoring case).
    static func canonical(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tag in tags {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            for genre in synonyms[trimmed.lowercased()] ?? (trimmed.isEmpty ? [] : [trimmed]) where seen.insert(genre.lowercased()).inserted {
                result.append(genre)
            }
        }
        return result
    }
}
