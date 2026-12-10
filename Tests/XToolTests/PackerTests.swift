import Foundation
import Testing
@testable import PackLib

@Test func cfBundleSupportedPlatformsFollowsBuildTriple() {
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios") == ["iPhoneOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios-simulator") == ["iPhoneSimulator"])

    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios17.0") == ["iPhoneOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-ios17.0-simulator") == ["iPhoneSimulator"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "x86_64-apple-ios-simulator") == ["iPhoneSimulator"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-macosx") == ["MacOSX"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "x86_64-apple-macosx") == ["MacOSX"])

    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-watchos") == ["WatchOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64_32-apple-watchos") == ["WatchOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-watchos10.0") == ["WatchOS"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "arm64-apple-watchos-simulator") == ["WatchSimulator"])
    #expect(Packer.cfBundleSupportedPlatforms(for: "x86_64-apple-watchos-simulator") == ["WatchSimulator"])

    #expect(Packer.cfBundleSupportedPlatforms(for: "unknown-triple") == ["iPhoneOS"])
}

@Test func swiftBuildPlatformNameFollowsBuildTriple() {
    #expect(Packer.swiftBuildPlatformName(for: "arm64-apple-ios") == "iphoneos")
    #expect(Packer.swiftBuildPlatformName(for: "arm64-apple-ios-simulator") == "iphonesimulator")
    #expect(Packer.swiftBuildPlatformName(for: "arm64-apple-watchos") == "watchos")
    #expect(Packer.swiftBuildPlatformName(for: "arm64_32-apple-watchos") == "watchos")
    #expect(Packer.swiftBuildPlatformName(for: "arm64-apple-watchos-simulator") == "watchsimulator")
    #expect(Packer.swiftBuildPlatformName(for: "x86_64-apple-watchos-simulator") == "watchsimulator")
    #expect(Packer.swiftBuildPlatformName(for: "arm64-apple-macosx") == "macosx")
}

@Test func watchTriplesFollowHostTripleAndArchitectures() {
    #expect(
        Packer.watchTriples(for: nil, hostTriple: "arm64-apple-ios")
            == ["arm64-apple-watchos", "arm64_32-apple-watchos"]
    )
    #expect(
        Packer.watchTriples(for: ["arm64"], hostTriple: "arm64-apple-ios")
            == ["arm64-apple-watchos"]
    )
    #expect(
        Packer.watchTriples(for: ["arm64", "x86_64"], hostTriple: "arm64-apple-ios")
            == ["arm64-apple-watchos"]
    )
    #expect(
        Packer.watchTriples(for: ["x86_64"], hostTriple: "arm64-apple-ios")
            == ["arm64-apple-watchos", "arm64_32-apple-watchos"]
    )
    #expect(
        Packer.watchTriples(for: nil, hostTriple: "arm64-apple-ios-simulator")
            == ["arm64-apple-watchos-simulator"]
    )
    #expect(
        Packer.watchTriples(for: ["arm64", "x86_64", "arm64_32"], hostTriple: "arm64-apple-ios-simulator")
            == ["arm64-apple-watchos-simulator", "x86_64-apple-watchos-simulator"]
    )
}

@Test func packSchemaDecodesWatchAppYAML() async throws {
    let yaml = """
    version: 1
    orgID: com.example
    product: MyApp
    watchApp:
      product: MyWatchApp
      bundleID: com.example.MyApp.watchkitapp
      infoPath: WatchInfo.plist
      resources:
        - WatchAssets
      entitlementsPath: Watch.entitlements
      iconPath: WatchIcon.png
      architectures:
        - arm64
        - arm64_32
    """
    let tempURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("xtool-watch-schema-\(UUID().uuidString).yml")
    defer { try? FileManager.default.removeItem(at: tempURL) }
    try Data(yaml.utf8).write(to: tempURL)

    let schema = try await PackSchema(url: tempURL)
    let watchApp = try #require(schema.watchApp)
    #expect(watchApp.product == "MyWatchApp")
    #expect(watchApp.bundleID == "com.example.MyApp.watchkitapp")
    #expect(watchApp.infoPath == "WatchInfo.plist")
    #expect(watchApp.resources == ["WatchAssets"])
    #expect(watchApp.entitlementsPath == "Watch.entitlements")
    #expect(watchApp.iconPath == "WatchIcon.png")
    #expect(watchApp.architectures == ["arm64", "arm64_32"])
}

@Test func packSchemaValidatesWatchAppFields() {
    #expect(throws: Error.self) {
        _ = try PackSchema(validating: PackSchemaBase(
            version: .v1,
            orgID: "com.example",
            watchApp: .init(product: "MyWatchApp", iconPath: "icon.jpg")
        ))
    }
    #expect(throws: Error.self) {
        _ = try PackSchema(validating: PackSchemaBase(
            version: .v1,
            orgID: "com.example",
            watchApp: .init(product: "MyWatchApp", architectures: [])
        ))
    }
    #expect(throws: Error.self) {
        _ = try PackSchema(validating: PackSchemaBase(
            version: .v1,
            orgID: "com.example",
            watchApp: .init(product: "MyWatchApp", architectures: ["armv7k"])
        ))
    }
}

@Test func watchApplicationProductDirectoryLivesInWatchFolder() {
    let baseDir = URL(fileURLWithPath: "/tmp/MyApp.app", isDirectory: true)
    let watchProduct = Plan.Product(
        type: .watchApplication,
        product: "MyWatchApp",
        deploymentTarget: "9.0",
        bundleID: "com.example.MyApp.MyWatchApp",
        infoPlist: [:],
        resources: []
    )
    let dir = watchProduct.directory(inApp: baseDir)
    #expect(dir.path == "/tmp/MyApp.app/Watch/MyWatchApp.app")
    #expect(watchProduct.targetName == "MyWatchApp-WatchApp")
    #expect(watchProduct.type.isWatchApplication)
    #expect(!watchProduct.type.isExtension)
}
