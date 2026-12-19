// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FujiPTP",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "FujiPTP", targets: ["FujiPTP"]),
    ],
    targets: [
        // Vendored libfuji core + libpict subset, behind koko_ptp.h.
        // See Sources/CFuji/VENDOR.md for upstream commits and the file list.
        .target(
            name: "CFuji",
            path: "Sources/CFuji",
            exclude: [
                "VENDOR.md",
                "patches",
                "vendor/libfuji/LICENSE",
                "vendor/libpict/LICENSE",
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("vendor/libfuji"),
                .headerSearchPath("vendor/libpict"),
            ]
        ),
        .target(
            name: "FujiPTP",
            dependencies: ["CFuji"]
        ),
        .testTarget(
            name: "FujiPTPTests",
            dependencies: ["FujiPTP"]
        ),
    ]
)
