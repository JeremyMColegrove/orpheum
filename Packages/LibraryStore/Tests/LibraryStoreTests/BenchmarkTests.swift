import Foundation
import MediaCore
import Testing
@testable import LibraryStore

/// A search returns in under 50 ms on a 5,000-item synthetic library.
@Suite struct BenchmarkTests {
    static let words = ["shadow", "river", "night", "empire", "silent", "golden", "winter", "last", "storm", "city",
                        "dream", "iron", "lost", "garden", "fire", "ocean", "broken", "star", "machine", "secret",
                        "hunter", "crimson", "echo", "wild", "glass", "kingdom", "north", "paper", "velvet", "midnight"]
    static let names = ["Ava Stone", "Liam Hart", "Noah Reyes", "Mia Chen", "Ezra Cole", "Zoë Laurent", "Ivan Petrov",
                        "Sofia Marín", "Kenji Sato", "Amara Obi", "Lucas Berg", "Nina Rossi"]
    static let genres = ["Action", "Drama", "Comedy", "Thriller", "Science Fiction", "Horror", "Romance", "Documentary"]

    /// Deterministic pseudo-random library: titles of 2–4 words, a summary, five cast members, a version.
    static func library(count: Int) -> [MediaItem] {
        var seed: UInt64 = 0x5EED
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        return (0..<count).map { index in
            let title = (0..<(2 + next(3))).map { _ in words[next(words.count)].capitalized }.joined(separator: " ")
            return Make.movie(String(index), title, year: 1950 + next(75), updated: Double(next(100_000))) { item in
                item.summary = (0..<25).map { _ in words[next(words.count)] }.joined(separator: " ")
                item.genres = [genres[next(genres.count)], genres[next(genres.count)]]
                item.cast = (0..<5).map { _ in Person(name: names[next(names.count)], role: words[next(words.count)].capitalized, image: nil) }
                item.directors = [names[next(names.count)]]
                item.media = [Make.version(width: [1280, 1920, 3840][next(3)], height: [720, 1080, 2160][next(3)],
                                           range: [.sdr, .hdr10, .dolbyVision(profile: 8)][next(3)], atmos: next(4) == 0)]
            }
        }
    }

    @Test func searchUnder50msOn5000Items() async throws {
        let store = try await LibraryStore.with(Self.library(count: 5_000))
        #expect(try await store.count(matching: LibraryFilter()) == 5_000)

        let queries = ["shadow", "atri", "night river", "marín", "midn", "storm city", "go", "velvet echo kingdom"]
        let filtered: LibraryFilter = {
            var filter = LibraryFilter(text: "fire")
            filter.genres = ["Drama", "Thriller"]
            filter.dynamicRanges = DynamicRangeKind.allHDR
            filter.watch = .unwatched
            return filter
        }()
        // Warm up (statement preparation, page cache).
        for query in queries { _ = try await store.search(query) }

        let clock = ContinuousClock()
        var worst = Duration.zero
        for _ in 0..<5 {
            for query in queries {
                let elapsed = try await clock.measure { _ = try await store.search(query) }
                worst = max(worst, elapsed)
            }
            let elapsed = try await clock.measure { _ = try await store.items(matching: filtered, limit: 50) }
            worst = max(worst, elapsed)
        }
        print("LibraryStore search benchmark: slowest of \(5 * (queries.count + 1)) queries on 5,000 items took \(worst)")
        #expect(worst < .milliseconds(50))
        #expect(try await !store.search("shadow").isEmpty)
    }
}
