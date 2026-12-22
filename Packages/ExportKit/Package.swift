// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ExportKit",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "ExportKit", targets: ["ExportKit"])
    ],
    dependencies: [
        .package(path: "../HNCore"),
        .package(url: "https://github.com/scinfu/SwiftSoup", from: "2.7.5"),
        .package(url: "https://github.com/weichsel/ZIPFoundation", from: "0.9.19")
    ],
    targets: [
        .target(
            name: "ExportKit",
            dependencies: [
                "HNCore",
                "SwiftSoup",
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ]
        ),
        .testTarget(
            name: "ExportKitTests",
            dependencies: [
                "ExportKit",
                "HNCore",
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ]
        )
    ]
)
