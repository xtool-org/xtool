// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "ComposeDemo",
    platforms: [.iOS("18.5")],
    products: [
        .library(name: "ComposeDemo", targets: ["ComposeDemo"]),
    ],
    targets: [
        .target(
            name: "ComposeDemo",
            dependencies: ["ComposeProbe"],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("CoreText"),
                .linkedFramework("Metal"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("UIKit"),
            ]
        ),
        .binaryTarget(name: "ComposeProbe", path: "Frameworks/ComposeProbe.xcframework"),
    ]
)
