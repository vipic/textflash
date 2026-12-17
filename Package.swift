// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TextFlash",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "TextFlash",
            targets: ["TextFlash"]
        ),
        .executable(name: "TextFlashE2E", targets: ["TextFlashE2E"]),
        .executable(
            name: "TextFlashReleaseSmoke",
            targets: ["TextFlashReleaseSmoke"]
        ),
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "TextFlash",
            path: "Sources/TextFlash",
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "TextFlashTests",
            dependencies: ["TextFlash"],
            path: "Tests/TextFlashTests"
        ),
        .executableTarget(name: "TextFlashE2E", linkerSettings: [.linkedFramework("AppKit")]),
        .executableTarget(
            name: "TextFlashReleaseSmoke",
            path: "Sources/TextFlashReleaseSmoke",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
