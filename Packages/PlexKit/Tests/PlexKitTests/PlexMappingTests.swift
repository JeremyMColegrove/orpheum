import Foundation
import MediaCore
import Testing
@testable import PlexKit

/// Plex-specific values become MediaCore's backend-neutral ones.
@Suite struct PlexMappingTests {
    @Test(arguments: [
        ("imdb://tt1877830", ExternalID(provider: .imdb, value: "tt1877830")),
        ("tmdb://414906", ExternalID(provider: .tmdb, value: "414906")),
        ("tvdb://15778", ExternalID(provider: .tvdb, value: "15778")),
        ("plex://movie/5d776c6fad5437001f7be040", ExternalID(provider: .plex, value: "movie/5d776c6fad5437001f7be040")),
        ("com.plexapp.agents.imdb://tt0147746?lang=en", ExternalID(provider: .imdb, value: "tt0147746")),
        ("com.plexapp.agents.themoviedb://513?lang=en", ExternalID(provider: .tmdb, value: "513")),
    ])
    func guidsBecomeExternalIDs(guid: String, expected: ExternalID) {
        #expect(ExternalID(plexGuid: guid) == expected)
    }

    @Test func serverLocalGuidsAreDropped() {
        #expect(ExternalID(plexGuid: "local://4100") == nil)
        #expect(ExternalID(plexGuid: "not a guid") == nil)
        #expect(ExternalID(plexGuid: "imdb://") == nil)
    }

    /// Listings carry `Guid[]` with includeGuids=1 (verified on the test server).
    @Test func listingWithGuidsHasCatalogueIDs() throws {
        let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"3688","type":"movie","guid":"plex://movie/5d77","Guid":[{"id":"imdb://tt1877830"},{"id":"tmdb://414906"}],"thumb":"/library/metadata/3688/thumb/1","viewOffset":61500,"parentRatingKey":"9"}]}}"#
        let response = try JSONDecoder().decode(ContainerResponse<MetadataContainer>.self, from: Data(json.utf8))
        let item = try #require(response.MediaContainer.Metadata?.first?.value).item(serverID: "s")
        #expect(item.externalIDs.map(\.description) == ["plex://movie/5d77", "imdb://tt1877830", "tmdb://414906"])
        #expect(item.primaryImage == ImageRef(rawValue: "/library/metadata/3688/thumb/1"))
        #expect(item.resumePosition == 61.5)
        #expect(item.parentID == ItemID(serverID: "s", key: "9"))
    }

    /// Shapes copied from a real detail response (PMS 1.43.6, includeExtras=1&includeReviews=1), values made up.
    @Test func detailHasLogoRatingsReviewsAndExtras() throws {
        let json = #"""
        {"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","title":"T","tagline":"A line.",
          "Image":[{"type":"coverPoster","url":"/p"},{"type":"background","url":"/b"},{"type":"clearLogo","url":"/library/metadata/1/clearLogo/2"}],
          "Rating":[{"image":"imdb://image.rating","value":8.7,"type":"audience"},
                    {"image":"rottentomatoes://image.rating.ripe","value":7.3,"type":"critic"},
                    {"image":"rottentomatoes://image.rating.spilled","value":4.1,"type":"audience"},
                    {"image":"themoviedb://image.rating","value":8.5,"type":"audience"}],
          "Review":[{"tag":"A Critic","text":"Good.","image":"rottentomatoes://image.review.fresh","link":"https://example.com/r","source":"Paper"},
                    {"tag":"B","text":"","source":"X"}],
          "UltraBlurColors":{"topLeft":"12323f","topRight":"03030f","bottomRight":"295e78","bottomLeft":"2d6484"},
          "Extras":{"size":1,"Metadata":[{"ratingKey":"9","type":"clip","subtype":"trailer","extraType":1,"title":"Trailer","duration":148000}]}}]}}
        """#
        let response = try JSONDecoder().decode(ContainerResponse<MetadataContainer>.self, from: Data(json.utf8))
        let detail = try #require(response.MediaContainer.Metadata?.first?.value).detail(serverID: "s")
        #expect(detail.item.logo == ImageRef(rawValue: "/library/metadata/1/clearLogo/2"))
        #expect(detail.item.tagline == "A line.")
        #expect(detail.item.ratings == [
            Rating(provider: .imdb, kind: .audience, value: 8.7),
            Rating(provider: .rottenTomatoes, kind: .critic, value: 7.3, isPositive: true),
            Rating(provider: .rottenTomatoes, kind: .audience, value: 4.1, isPositive: false),
            Rating(provider: .tmdb, kind: .audience, value: 8.5),
        ])
        #expect(detail.reviews == [Review(author: "A Critic", source: "Paper", text: "Good.", link: URL(string: "https://example.com/r"), isPositive: true)])
        #expect(detail.item.ambientColors?.topLeft == RGBColor(hex: "12323f"))
        #expect(detail.extras.count == 1)
        #expect(detail.extras.first?.extraKind == .trailer)
        #expect(detail.extras.first?.duration == 148)
        #expect(detail.item.extraKind == nil)
    }

    /// An extra whose media and part have no IDs, streaming from another host, is still playable.
    @Test func extraWithoutMediaIDsKeepsItsStream() throws {
        let json = #"""
        {"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","title":"T",
          "Extras":{"size":1,"Metadata":[{"ratingKey":"9","type":"clip","subtype":"trailer","title":"Trailer",
            "Media":[{"container":"mp4","videoCodec":"h264","Part":[{"key":"https://cdn.example.com/t.mp4"}]}]}]}}]}}
        """#
        let response = try JSONDecoder().decode(ContainerResponse<MetadataContainer>.self, from: Data(json.utf8))
        let detail = try #require(response.MediaContainer.Metadata?.first?.value).detail(serverID: "s")
        let part = try #require(detail.extras.first?.media.first?.parts.first)
        #expect(part.key == "https://cdn.example.com/t.mp4")
        #expect(PlexServerAPI.externalURL(part.key) == URL(string: "https://cdn.example.com/t.mp4"))
        #expect(PlexServerAPI.externalURL("/library/parts/1/file.mkv") == nil)
    }

    /// A key with its own query (online trailers) keeps it as a query, next to the token.
    @Test func keyWithQueryStaysAQuery() throws {
        let base = try #require(URL(string: "http://10.0.0.2:32400"))
        let url = base.plexURL(path: "/services/iva/assets/785881/video.mp4?fmt=4&bitrate=750", query: [URLQueryItem(name: "X-Plex-Token", value: "t")])
        #expect(url.absoluteString == "http://10.0.0.2:32400/services/iva/assets/785881/video.mp4?fmt=4&bitrate=750&X-Plex-Token=t")
        #expect(base.plexURL(path: "/library/parts/1/file.mkv", query: []).absoluteString == "http://10.0.0.2:32400/library/parts/1/file.mkv")
    }

    @Test func plexTypeNumbers() {
        #expect([ItemType.movie, .show, .season, .episode, .artist, .album, .track].map(\.plexTypeNumber) == [1, 2, 3, 4, 8, 9, 10])
        #expect(ItemType.other("photo").plexTypeNumber == nil)
    }
}
