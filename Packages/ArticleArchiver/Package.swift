// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ArticleArchiver",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "ArticleArchiver", targets: ["ArticleArchiver"])
    ],
    dependencies: [
        .package(path: "../HNCore"),
        .package(path: "../OfflineStorage"),
        .package(url: "https://github.com/scinfu/SwiftSoup", from: "2.7.5"),
        .package(url: "https://github.com/kean/Nuke", from: "14.0.0")
    ],
    targets: [
        .target(
            name: "ArticleArchiver",
            dependencies: [
                "HNCore",
                "OfflineStorage",
                "SwiftSoup",
                .product(name: "Nuke", package: "Nuke")
            ],
            resources: [
                .copy("Resources/Readability.js")
            ]
        ),
        .testTarget(
            name: "ArticleArchiverTests",
            dependencies: ["ArticleArchiver", "HNCore", "OfflineStorage", "SwiftSoup"]
        )
    ]
)
