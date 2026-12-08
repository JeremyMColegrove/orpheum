// swift-tools-version:6.0
import PackageDescription

// The Plex backend: maps Plex's API into MediaCore's models. The only module that knows Plex.
let package = Package(
    name: "PlexKit",
    platforms: [.macOS(.v15), .tvOS(.v18), .iOS(.v18)],
    products: [
        .library(name: "PlexKit", targets: ["PlexKit"]),
        // For test targets only: a fake plex.tv account and media server (`FakePlexServer`).
        .library(name: "PlexKitTestSupport", targets: ["PlexKitTestSupport"]),
    ],
    dependencies: [
        .package(path: "../MediaCore"),
    ],
    targets: [
        .target(name: "PlexKit", dependencies: ["MediaCore"]),
        // Foundation only: it speaks Plex's HTTP, so it needs none of PlexKit's types.
        .target(name: "PlexKitTestSupport"),
        .testTarget(name: "PlexKitTests", dependencies: [
            "PlexKit",
            "PlexKitTestSupport",
            .product(name: "MediaCoreTestSupport", package: "MediaCore"),
        ]),
    ]
)
