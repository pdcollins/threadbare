// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HNCore",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "HNCore", targets: ["HNCore"])
    ],
    targets: [
        .target(name: "HNCore"),
        .testTarget(name: "HNCoreTests", dependencies: ["HNCore"])
    ]
)
