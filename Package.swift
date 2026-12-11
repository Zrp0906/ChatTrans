// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChatTrans",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "TransCore",
            targets: ["TransCore"]
        ),
        .executable(
            name: "ChatTrans",
            targets: ["ChatTransApp"]
        )
    ],
    targets: [
        .target(
            name: "TransCore",
            path: "Sources/TransCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ChatTransApp",
            dependencies: ["TransCore"],
            path: "Sources/ChatTransApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "TransCoreTests",
            dependencies: ["TransCore"],
            path: "Tests/TransCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
