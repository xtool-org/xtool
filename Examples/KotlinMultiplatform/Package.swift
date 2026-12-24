// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "KotlinCounter",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "KotlinCounter", targets: ["KotlinCounter"]),
    ],
    targets: [
        .target(name: "KotlinCounter", dependencies: ["Shared"]),
        .binaryTarget(name: "Shared", path: "Frameworks/Shared.xcframework"),
    ]
)
