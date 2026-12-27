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
      extensions:
        - product: MyWatchWidgets
          bundleID: com.example.MyApp.watchkitapp.widgets
          infoPath: WatchWidgets-Info.plist
          resources:
            - WidgetAssets
          entitlementsPath: WatchWidgets.entitlements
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
    let watchExt = try #require(watchApp.extensions?.first)
    #expect(watchExt.product == "MyWatchWidgets")
    #expect(watchExt.bundleID == "com.example.MyApp.watchkitapp.widgets")
    #expect(watchExt.infoPath == "WatchWidgets-Info.plist")
    #expect(watchExt.resources == ["WidgetAssets"])
    #expect(watchExt.entitlementsPath == "WatchWidgets.entitlements")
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
    #expect(watchProduct.type.isWatchTarget)
    #expect(!watchProduct.type.isExtension)

    let watchExt = Plan.Product(
        type: .watchAppExtension(watchApp: "MyWatchApp"),
        product: "MyWatchWidgets",
        deploymentTarget: "9.0",
        bundleID: "com.example.MyApp.MyWatchApp.MyWatchWidgets",
        infoPlist: [:],
        resources: []
    )
    let extDir = watchExt.directory(inApp: baseDir)
    #expect(extDir.path == "/tmp/MyApp.app/Watch/MyWatchApp.app/PlugIns/MyWatchWidgets.appex")
    #expect(watchExt.targetName == "MyWatchWidgets-WatchExtension")
    #expect(!watchExt.type.isWatchApplication)
    #expect(watchExt.type.isWatchTarget)
    #expect(watchExt.type.isExtension)
}

@Test func buildInfoPlistSetsPlatformKeysAndCFBundleIcons() {
    let iosApp = Plan.Product(
        type: .application,
        product: "MyApp",
        deploymentTarget: "17.0",
        bundleID: "com.example.MyApp",
        infoPlist: [:],
        resources: [],
        iconPath: "Resources/AppIcon.png"
    )
    let iosPlist = Packer.buildInfoPlist(for: iosApp, triple: "arm64-apple-ios")
    #expect(iosPlist["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneOS"])
    #expect(iosPlist["LSRequiresIPhoneOS"] as? Bool == true)
    #expect(iosPlist["CFBundleIconFile"] as? String == "AppIcon")
    let iosIcons = iosPlist["CFBundleIcons"] as? [String: Any]
    let iosPrimary = iosIcons?["CFBundlePrimaryIcon"] as? [String: Any]
    #expect(iosPrimary?["CFBundleIconFiles"] as? [String] == ["AppIcon"])

    let watchApp = Plan.Product(
        type: .watchApplication,
        product: "MyWatchApp",
        deploymentTarget: "10.0",
        bundleID: "com.example.MyApp.MyWatchApp",
        infoPlist: ["WKApplication": true],
        resources: [],
        iconPath: "Resources/WatchIcon.png"
    )
    let watchPlist = Packer.buildInfoPlist(for: watchApp, triple: "arm64-apple-watchos")
    #expect(watchPlist["CFBundleSupportedPlatforms"] as? [String] == ["WatchOS"])
    #expect(watchPlist["LSRequiresIPhoneOS"] == nil)
    #expect(watchPlist["UIRequiredDeviceCapabilities"] == nil)
    #expect(watchPlist["CFBundleIconFile"] as? String == "WatchIcon")
    let watchIcons = watchPlist["CFBundleIcons"] as? [String: Any]
    let watchPrimary = watchIcons?["CFBundlePrimaryIcon"] as? [String: Any]
    #expect(watchPrimary?["CFBundleIconFiles"] as? [String] == ["WatchIcon"])

    let standaloneWatchPlist = Packer.buildInfoPlist(for: iosApp, triple: "arm64-apple-watchos")
    #expect(standaloneWatchPlist["CFBundleSupportedPlatforms"] as? [String] == ["WatchOS"])
    #expect(standaloneWatchPlist["LSRequiresIPhoneOS"] == nil)

    let watchExt = Plan.Product(
        type: .watchAppExtension(watchApp: "MyWatchApp"),
        product: "MyWatchWidgets",
        deploymentTarget: "10.0",
        bundleID: "com.example.MyApp.MyWatchApp.MyWatchWidgets",
        infoPlist: ["NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]],
        resources: []
    )
    let watchExtPlist = Packer.buildInfoPlist(for: watchExt, triple: "arm64-apple-watchos")
    #expect(watchExtPlist["CFBundleSupportedPlatforms"] as? [String] == ["WatchOS"])
    #expect(watchExtPlist["LSRequiresIPhoneOS"] == nil)
}

@Test func xcodePackerEmbedsWatchAppInWatchFolderWithWatchOSSettings() async throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("XcodePackerWatchTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }
    try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

    let iosApp = Plan.Product(
        type: .application,
        product: "MyApp",
        deploymentTarget: "17.0",
        bundleID: "com.example.MyApp",
        infoPlist: ["UIDeviceFamily": [1, 2]],
        resources: []
    )
    let watchApp = Plan.Product(
        type: .watchApplication,
        product: "MyWatchApp",
        deploymentTarget: "10.0",
        bundleID: "com.example.MyApp.MyWatchApp",
        infoPlist: [
            "UIDeviceFamily": [4],
            "WKApplication": true,
            "WKCompanionAppBundleIdentifier": "com.example.MyApp",
        ],
        resources: []
    )
    let watchExt = Plan.Product(
        type: .watchAppExtension(watchApp: "MyWatchApp"),
        product: "MyWatchWidgets",
        deploymentTarget: "10.0",
        bundleID: "com.example.MyApp.MyWatchApp.MyWatchWidgets",
        infoPlist: [
            "UIDeviceFamily": [4],
            "NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"],
        ],
        resources: []
    )
    let plan = Plan(app: iosApp, extensions: [], watchApp: watchApp, watchExtensions: [watchExt])

    let workspaceURL = try await XcodePacker(plan: plan).createProject(at: tempRoot)
    #expect(fm.fileExists(atPath: workspaceURL.path))

    let pbxprojURL = tempRoot.appendingPathComponent("xtool/.xtool-tmp/MyApp.xcodeproj/project.pbxproj")
    let pbxproj = try String(contentsOf: pbxprojURL, encoding: .utf8)
    #expect(pbxproj.contains("Embed Watch Content"))
    #expect(pbxproj.contains("Embed Watch App Extensions"))
    #expect(pbxproj.contains("$(CONTENTS_FOLDER_PATH)/Watch"))
    #expect(pbxproj.contains("SDKROOT = watchos"))
    #expect(pbxproj.contains("WATCHOS_DEPLOYMENT_TARGET = 10.0"))
    #expect(pbxproj.contains("TARGETED_DEVICE_FAMILY = 4"))
    #expect(pbxproj.contains("MyWatchApp-WatchApp.app"))
    #expect(pbxproj.contains("MyWatchWidgets-WatchExtension.appex"))

    let watchInfoURL = tempRoot.appendingPathComponent("xtool/.xtool-tmp/MyWatchApp/Info.plist")
    let watchInfoData = try Data(contentsOf: watchInfoURL)
    let watchInfo = try #require(
        PropertyListSerialization.propertyList(from: watchInfoData, format: nil) as? [String: Any]
    )
    #expect(watchInfo["WKApplication"] as? Bool == true)
    #expect(watchInfo["WKCompanionAppBundleIdentifier"] as? String == "com.example.MyApp")
}
