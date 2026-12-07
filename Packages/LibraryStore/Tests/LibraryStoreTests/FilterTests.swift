import Foundation
import MediaCore
import Testing
@testable import LibraryStore

/// Every filter alone, then combined.
@Suite struct FilterTests {
    static let items: [MediaItem] = [
        Make.movie("heat", "Heat", year: 1995, updated: 1_000) {
            $0.genres = ["Crime", "Drama"]
            $0.directors = ["Michael Mann"]
            $0.cast = [Person(name: "Al Pacino", role: "Vincent Hanna", image: nil)]
            $0.duration = 10_200
            $0.playCount = 1
            $0.media = [Make.version(width: 1920, height: 800)]
        },
        Make.movie("dune", "Dune", year: 2021, updated: 3_000) {
            $0.genres = ["Science Fiction"]
            $0.duration = 9_300
            $0.resumePosition = 600
            $0.media = [Make.version(width: 3840, height: 1606, range: .dolbyVision(profile: 8), audio: "truehd", atmos: true)]
        },
        Make.movie("alien", "Alien", year: 1979, updated: 2_000) {
            $0.genres = ["Science Fiction", "Horror"]
            $0.duration = 7_000
            $0.cast = [Person(name: "Sigourney Weaver", role: "Ripley", image: nil)]
            $0.media = [Make.version(width: 720, height: 480, audio: "dca"),
                        Make.version(width: 3840, height: 2160, range: .hdr10, audio: "eac3", id: "v2")]
        },
        Make.movie("insider", "The Insider", year: 1999, updated: 1_500) {
            $0.sortTitle = "Insider"
            $0.genres = ["Drama"]
            $0.directors = ["Michael Mann"]
            $0.duration = 9_480
            $0.media = [Make.version(width: 1280, height: 720, audio: "ac3")]
        },
        Make.show("wire", "The Wire", leaves: 2, viewed: 1),
        Make.season("wire-1", show: "wire", index: 1),
        Make.episode("wire-1-1", "The Target", show: "wire", season: "wire-1", index: 1,
                     version: Make.version(width: 3840, height: 2160, range: .hdr10Plus)),
        Make.episode("wire-1-2", "The Detail", show: "wire", season: "wire-1", index: 2),
    ]

    func store() async throws -> LibraryStore {
        try await LibraryStore.with(Self.items, libraries: [.movies(), .shows()])
    }

    func keys(_ configure: (inout LibraryFilter) -> Void) async throws -> Set<String> {
        var filter = LibraryFilter()
        configure(&filter)
        return Set(try await store().keys(filter))
    }

    let movies: Set<String> = ["heat", "dune", "alien", "insider"]

    @Test func noFilterListsEverythingButSeasons() async throws {
        #expect(try await keys { _ in } == movies.union(["wire", "wire-1-1", "wire-1-2"]))
    }

    @Test func onlyTheseItems() async throws {
        let ids: Set<ItemID> = [ItemID(serverID: serverA, key: "heat"), ItemID(serverID: serverA, key: "wire"),
                                ItemID(serverID: "elsewhere", key: "dune")]
        #expect(try await keys { $0.onlyItems = ids } == ["heat", "wire"])
        #expect(try await keys { $0.onlyItems = [] }.isEmpty)
    }

    @Test func libraryTypeAndItemType() async throws {
        #expect(try await keys { $0.libraryTypes = [.movie] } == movies)
        #expect(try await keys { $0.libraryTypes = [.show]; $0.types = [.show] } == ["wire"])
        #expect(try await keys { $0.types = [.season] } == ["wire-1"])
        #expect(try await keys { $0.libraries = [LibraryRef(.shows())]; $0.types = [.episode] } == ["wire-1-1", "wire-1-2"])
    }

    @Test func watchState() async throws {
        #expect(try await keys { $0.libraryTypes = [.movie]; $0.watch = .unwatched } == ["dune", "alien", "insider"])
        #expect(try await keys { $0.libraryTypes = [.movie]; $0.watch = .watched } == ["heat"])
        #expect(try await keys { $0.libraryTypes = [.movie]; $0.watch = .inProgress } == ["dune"])
        // Shows are judged by their episode counts: 1 of 2 watched.
        #expect(try await keys { $0.types = [.show]; $0.watch = .unwatched } == ["wire"])
        #expect(try await keys { $0.types = [.show]; $0.watch = .inProgress } == ["wire"])
        #expect(try await keys { $0.types = [.show]; $0.watch = .watched }.isEmpty)
    }

    @Test func yearRangeAndDecade() async throws {
        #expect(try await keys { $0.years = 1990...1999 } == ["heat", "insider"])
        #expect(try await keys { $0.decade = 1970 } == ["alien"])
        #expect(try await keys { $0.decade = 1990; $0.years = 1996...2000 } == ["insider"])
    }

    @Test func genreMatchesAnyAndIgnoresCase() async throws {
        #expect(try await keys { $0.genres = ["horror", "Crime"] } == ["alien", "heat"])
        #expect(try await keys { $0.genres = ["Western"] }.isEmpty)
    }

    @Test func personIsCastDirectorOrWriter() async throws {
        #expect(try await keys { $0.person = "Michael Mann" } == ["heat", "insider"])
        #expect(try await keys { $0.person = "sigourney weaver" } == ["alien"])
        #expect(try await keys { $0.person = "Ripley" }.isEmpty, "character names are searchable, not a person filter")
    }

    @Test func runtimeRange() async throws {
        #expect(try await keys { $0.runtime = 9_000...10_000 } == ["dune", "insider"])
    }

    /// Width counts: a 3840×1606 scope film is 4K. Any version can match.
    @Test func resolution() async throws {
        #expect(try await keys { $0.resolutions = [.uhd4K]; $0.libraryTypes = [.movie] } == ["dune", "alien"])
        #expect(try await keys { $0.resolutions = [.hd1080] } == ["heat", "wire", "wire-1-2"], "the show matches through its 1080p episode")
        #expect(try await keys { $0.resolutions = [.hd720, .sd] } == ["insider", "alien"])
    }

    @Test func dynamicRange() async throws {
        #expect(try await keys { $0.dynamicRanges = [.dolbyVision] } == ["dune"])
        #expect(try await keys { $0.dynamicRanges = DynamicRangeKind.allHDR; $0.libraryTypes = [.movie] } == ["dune", "alien"])
        // Shows and seasons match through their episodes.
        #expect(try await keys { $0.dynamicRanges = [.hdr10Plus]; $0.types = [.show, .season, .episode] } == ["wire", "wire-1", "wire-1-1"])
    }

    @Test func audioFormat() async throws {
        #expect(try await keys { $0.atmos = true } == ["dune"])
        #expect(try await keys { $0.audioCodecs = ["DCA", "ac3"] } == ["alien", "insider"])
    }

    @Test func addedDate() async throws {
        #expect(try await keys { $0.addedAfter = Make.date(1_500); $0.libraryTypes = [.movie] } == ["dune", "alien", "insider"])
        #expect(try await keys { $0.addedBefore = Make.date(1_500); $0.libraryTypes = [.movie] } == ["heat"])
    }

    /// Media conditions must hold for one version: Alien has a DTS SD copy and an HDR10 4K copy.
    @Test func mediaConditionsApplyToTheSameVersion() async throws {
        #expect(try await keys { $0.dynamicRanges = [.hdr10]; $0.audioCodecs = ["dca"] }.isEmpty)
        #expect(try await keys { $0.dynamicRanges = [.hdr10]; $0.audioCodecs = ["eac3"] } == ["alien"])
    }

    @Test func combined() async throws {
        #expect(try await keys {
            $0.libraryTypes = [.movie]
            $0.watch = .unwatched
            $0.genres = ["Science Fiction"]
            $0.resolutions = [.uhd4K]
            $0.years = 1970...1989
        } == ["alien"])
        #expect(try await keys { $0.person = "Michael Mann"; $0.watch = .unwatched; $0.decade = 1990 } == ["insider"])
        #expect(try await keys { $0.text = "mann"; $0.runtime = 0...10_000 } == ["insider"])
    }

    @Test func sorting() async throws {
        let store = try await store()
        var filter = LibraryFilter()
        filter.libraryTypes = [.movie]
        filter.sort = .title
        #expect(try await store.keys(filter) == ["alien", "dune", "heat", "insider"], "sort titles: The Insider sorts as Insider")
        filter.sort = LibrarySort(.year, ascending: false)
        #expect(try await store.keys(filter) == ["dune", "insider", "heat", "alien"])
        filter.sort = .recentlyAdded
        #expect(try await store.keys(filter) == ["dune", "alien", "insider", "heat"])
        #expect(try await store.keys(filter, limit: 2) == ["dune", "alien"])
        #expect(try await store.items(matching: filter, limit: 2, offset: 2).map(\.id.key) == ["insider", "heat"])
    }

    @Test func genreList() async throws {
        #expect(try await store().genres() == ["Crime", "Drama", "Horror", "Science Fiction"])
    }
}
