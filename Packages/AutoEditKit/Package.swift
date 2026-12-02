// swift-tools-version: 6.0
import PackageDescription

// The auto-editing libraries CastSnip uses. No package dependencies; Apple frameworks only.
let package = Package(
    name: "AutoEditKit",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [
        .library(name: "AutoEditKit", targets: ["AutoEditKit"]),
        .library(name: "AutoEditTitles", targets: ["AutoEditTitles"]),
        .library(name: "AutoEditChapters", targets: ["AutoEditChapters"]),
        .library(name: "AutoEditChapterArt", targets: ["AutoEditChapterArt"]),
    ],
    targets: [
        // Sample-level DSP and real-time playback: always optimize, even in the app's Debug build.
        // unsafeFlags are allowed because this is a local (path) package.
        .target(name: "AutoEditKit", swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .testTarget(name: "AutoEditKitTests", dependencies: ["AutoEditKit"]),
        .target(name: "AutoEditTitles", resources: [.process("Resources")]),
        .testTarget(name: "AutoEditTitlesTests", dependencies: ["AutoEditTitles"]),
        .target(name: "AutoEditChapters", dependencies: ["AutoEditKit", "AutoEditTitles"], resources: [.copy("Resources/chapter-model.json")],
                swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]),
        .testTarget(name: "AutoEditChaptersTests", dependencies: ["AutoEditChapters", "AutoEditKit", "AutoEditTitles"]),
        .target(name: "AutoEditChapterArt"),
        .testTarget(name: "AutoEditChapterArtTests", dependencies: ["AutoEditChapterArt"]),
    ]
)
