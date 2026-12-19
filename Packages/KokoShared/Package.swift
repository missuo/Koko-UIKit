// swift-tools-version: 6.2
import PackageDescription

// Shared by the app and the Live Activity extension. Keep it tiny: no
// dependencies, nothing the extension doesn't need.
let package = Package(
    name: "KokoShared",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "KokoShared", targets: ["KokoShared"]),
    ],
    targets: [
        .target(name: "KokoShared"),
        .testTarget(name: "KokoSharedTests", dependencies: ["KokoShared"]),
    ]
)
