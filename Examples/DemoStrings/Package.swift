// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "DemoStrings",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "DemoStrings",
            targets: ["DemoStrings"]
        ),
    ],
    dependencies: [
        .package(path: "../ExampleSupport"),
    ],
    targets: [
        .target(
            name: "DemoStrings",
            dependencies: [
                "ExampleSupport",
            ],
            resources: [
                .process("Localizable.xcstrings"),
            ]
        ),
    ]
)
