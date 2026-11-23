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
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.7.1"),
    ],
    targets: [
        .executableTarget(
            name: "Streamy",
            dependencies: [
                .product(name: "ConvexMobile", package: "convex-swift"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/Streamy",
            // Sparkle.framework is copied into Contents/Frameworks by scripts/build-app.sh.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
    ]
)
