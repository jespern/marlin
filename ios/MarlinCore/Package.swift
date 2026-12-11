// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarlinCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "MarlinCore",
            targets: ["MarlinCore"]
        ),
    ],
    targets: [
        .target(
            name: "MarlinCore",
            path: "Sources/MarlinCore"
        ),
        .testTarget(
            name: "MarlinCoreTests",
            dependencies: ["MarlinCore"],
            path: "Tests/MarlinCoreTests"
        ),
    ]
)
