// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Streamy",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Streamy", targets: ["Streamy"]),
    ],
    targets: [
        .executableTarget(
            name: "Streamy",
            path: "Sources/Streamy"
        ),
    ]
)
