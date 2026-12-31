// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "S3FinderCore",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "S3FinderCore",
            targets: ["S3FinderCore"]
        )
    ],
    targets: [
        .target(
            name: "S3FinderCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "S3FinderCoreTests",
            dependencies: ["S3FinderCore"]
        )
    ]
)
