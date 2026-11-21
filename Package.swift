// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Streamy",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Streamy", targets: ["Streamy"]),
    ],
    dependencies: [
        .package(url: "https://github.com/get-convex/convex-swift", exact: "0.8.2"),
    ],
    targets: [
        .executableTarget(
            name: "Streamy",
            dependencies: [.product(name: "ConvexMobile", package: "convex-swift")],
            path: "Sources/Streamy"
        ),
    ]
)
