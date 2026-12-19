// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FujiBLE",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FujiBLE", targets: ["FujiBLE"]),
    ],
    targets: [
        .target(name: "FujiBLE"),
        .testTarget(name: "FujiBLETests", dependencies: ["FujiBLE"]),
    ]
)
