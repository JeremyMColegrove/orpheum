// swift-tools-version:6.0
import PackageDescription

// Every screen of the app, shared by the macOS, tvOS and iOS targets (docs/decisions.md).
// Screens are SwiftUI over AppCore's models and DesignSystem's components and tokens; the app
// targets keep only scenes, windows, menus and platform input.
let package = Package(
    name: "AppUI",
    platforms: [.macOS(.v15), .tvOS(.v18), .iOS(.v18)],
    products: [
        .library(name: "AppUI", targets: ["AppUI"]),
    ],
    dependencies: [
        .package(path: "../MediaCore"),
        .package(path: "../LibraryStore"),
        .package(path: "../AppCore"),
        .package(path: "../DesignSystem"),
    ],
    targets: [
        .target(name: "AppUI", dependencies: ["MediaCore", "LibraryStore", "AppCore", "DesignSystem"],
            // Licence texts, the acknowledgements list and the terms of use (Settings > About).
            resources: [.copy("Resources/Legal")],
            // UIWindow.avDisplayManager (Dolby Vision / frame-rate switching) is an AVKit category:
            // no AVKit symbol is referenced, so auto-linking leaves the framework out and the call
            // crashes with "unrecognized selector". Link it explicitly.
            linkerSettings: [.linkedFramework("AVKit", .when(platforms: [.tvOS]))]),
        .testTarget(name: "AppUITests", dependencies: ["AppUI", "AppCore", "MediaCore"]),
    ]
)
