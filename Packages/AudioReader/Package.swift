// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioReader",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "AudioReader", targets: ["AudioReader"])
    ],
    dependencies: [
        .package(path: "../HNCore")
    ],
    targets: [
        .target(name: "AudioReader", dependencies: ["HNCore"]),
        .testTarget(name: "AudioReaderTests", dependencies: ["AudioReader"])
    ]
)
