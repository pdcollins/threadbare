// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OfflineStorage",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "OfflineStorage", targets: ["OfflineStorage"])
    ],
    dependencies: [
        .package(path: "../HNCore"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1")
    ],
    targets: [
        .target(
            name: "OfflineStorage",
            dependencies: [
                "HNCore",
                .product(name: "GRDB", package: "GRDB.swift")
            ]
        ),
        .testTarget(
            name: "OfflineStorageTests",
            dependencies: ["OfflineStorage", "HNCore"]
        )
    ]
)
