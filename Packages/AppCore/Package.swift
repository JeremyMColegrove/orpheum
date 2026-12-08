// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AppCore",
    platforms: [.macOS(.v15), .tvOS(.v18), .iOS(.v18)],
    products: [
        .library(name: "AppCore", targets: ["AppCore"]),
    ],
    dependencies: [
        .package(path: "../MediaCore"),
        // Imported only by Sources/AppCore/Composition (enforced by scripts/lint-boundaries.sh).
        .package(path: "../PlexKit"),
        .package(path: "../LibraryStore"),
        .package(path: "../PlaybackKit"),
        .package(path: "../DesignSystem"),
    ],
    targets: [
        .target(name: "AppCore", dependencies: ["MediaCore", "PlexKit", "LibraryStore", "PlaybackKit", "DesignSystem"],
            // UIWindow.avDisplayManager (Dolby Vision / frame-rate switching) is an AVKit category:
            // no AVKit symbol is referenced, so auto-linking leaves the framework out and the call
            // crashes with "unrecognized selector". Link it explicitly.
            linkerSettings: [.linkedFramework("AVKit", .when(platforms: [.tvOS]))]),
        // The tests may name concrete backends (the sync integration test runs PlexKit against its fake server).
        .testTarget(name: "AppCoreTests", dependencies: ["AppCore", "MediaCore", "PlexKit", "LibraryStore", "PlaybackKit",
                                                                .product(name: "MediaCoreTestSupport", package: "MediaCore"),
                                                                .product(name: "PlexKitTestSupport", package: "PlexKit")]),
    ]
)
