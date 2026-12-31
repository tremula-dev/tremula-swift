// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Tremula",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
    ],
    products: [
        .library(
            name: "Tremula",
            targets: ["Tremula"]
        ),
    ],
    targets: [
        .target(
            name: "Tremula",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "TremulaTests",
            dependencies: ["Tremula"],
            exclude: ["Fixtures"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
