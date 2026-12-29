// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BenLaunch",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "BenLaunch", targets: ["BenLaunch"])
    ],
    targets: [
        .executableTarget(
            name: "BenLaunch",
            path: "Sources/BenLaunch",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
