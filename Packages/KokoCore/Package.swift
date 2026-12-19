// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KokoCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "KokoCore", targets: ["KokoCore"]),
    ],
    dependencies: [
        .package(path: "../FujiBLE"),
        .package(path: "../FujiPTP"),
        .package(path: "../KokoShared"),
    ],
    targets: [
        .target(
            name: "KokoCore",
            dependencies: [
                .product(name: "FujiBLE", package: "FujiBLE"),
                .product(name: "FujiPTP", package: "FujiPTP"),
                .product(name: "KokoShared", package: "KokoShared"),
            ]
        ),
        .testTarget(name: "KokoCoreTests", dependencies: ["KokoCore"]),
    ]
)
