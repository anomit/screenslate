// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "screenslate",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "screenslate", targets: ["screenslate"])
    ],
    targets: [
        .target(name: "ScrshotCore"),
        .executableTarget(
            name: "screenslate",
            dependencies: ["ScrshotCore"]
        ),
        .executableTarget(
            name: "checks",
            dependencies: ["ScrshotCore"]
        )
    ]
)
