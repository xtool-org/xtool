import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
@testable import XKit
@testable import XToolSupport
import XUtils

@Test func discoverEmbeddedBundlesFindsExtensionsWatchAppsAndWatchExtensions() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("WatchSigningTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let appRoot = tempRoot.appendingPathComponent("MyApp.app")
    let iosPlugin = appRoot.appendingPathComponent("PlugIns/ShareExtension.appex")
    let iosExtension = appRoot.appendingPathComponent("Extensions/NotificationExtension.appex")
    let watchApp = appRoot.appendingPathComponent("Watch/MyWatchApp.app")
    let watchPlugin = watchApp.appendingPathComponent("PlugIns/WatchWidget.appex")
    let watchExtension = watchApp.appendingPathComponent("Extensions/WatchComplication.appex")
    let ignoredDir = appRoot.appendingPathComponent("Watch/NotAnApp.framework")
    let ignoredFile = appRoot.appendingPathComponent("Watch/Stray.app")

    for dir in [iosPlugin, iosExtension, watchPlugin, watchExtension, ignoredDir] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    try Data("not a bundle".utf8).write(to: ignoredFile)

    let discovered = DeveloperServicesAddAppOperation.discoverEmbeddedBundles(in: appRoot)
    let paths = discovered.map { $0.standardizedFileURL.path }

    #expect(paths == [
        appRoot.standardizedFileURL.path,
        iosPlugin.standardizedFileURL.path,
        iosExtension.standardizedFileURL.path,
        watchApp.standardizedFileURL.path,
        watchPlugin.standardizedFileURL.path,
        watchExtension.standardizedFileURL.path,
    ])
}

@Test func rewriteCompanionReferencesUpdatesWatchCompanionBundleIDAndPreservesOtherKeys() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("WatchSigningTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let watchApp = tempRoot.appendingPathComponent("MyWatchApp.app")
    try fm.createDirectory(at: watchApp, withIntermediateDirectories: true)

    let originalPlist: [String: Any] = [
        "CFBundleIdentifier": "com.example.App.watchkitapp.TEAM123",
        "CFBundleExecutable": "MyWatchApp",
        "WKApplication": true,
        "WKCompanionAppBundleIdentifier": "com.example.App",
        "MinimumOSVersion": "10.0",
    ]
    let infoPlistURL = watchApp.appendingPathComponent("Info.plist")
    let data = try PropertyListSerialization.data(fromPropertyList: originalPlist, format: .xml, options: 0)
    try data.write(to: infoPlistURL)

    try AutoSigner.rewriteCompanionReferences(
        in: watchApp,
        mainBundleID: "com.example.App.TEAM123",
        mapping: [
            "com.example.App": "com.example.App.TEAM123",
            "com.example.App.watchkitapp": "com.example.App.watchkitapp.TEAM123",
        ]
    )

    let updatedData = try Data(contentsOf: infoPlistURL)
    let updated = try #require(
        PropertyListSerialization.propertyList(from: updatedData, format: nil) as? [String: Any]
    )

    #expect(updated["WKCompanionAppBundleIdentifier"] as? String == "com.example.App.TEAM123")
    #expect(updated["CFBundleIdentifier"] as? String == "com.example.App.watchkitapp.TEAM123")
    #expect(updated["CFBundleExecutable"] as? String == "MyWatchApp")
    #expect(updated["WKApplication"] as? Bool == true)
    #expect(updated["MinimumOSVersion"] as? String == "10.0")
}

@Test func rewriteCompanionReferencesFallsBackToMainBundleIDWhenUnmapped() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("WatchSigningTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let watchApp = tempRoot.appendingPathComponent("FallbackWatch.app")
    try fm.createDirectory(at: watchApp, withIntermediateDirectories: true)

    let originalPlist: [String: Any] = [
        "CFBundleIdentifier": "com.example.App.watchkitapp.TEAM123",
        "WKCompanionAppBundleIdentifier": "com.example.UnmappedCompanion",
    ]
    let infoPlistURL = watchApp.appendingPathComponent("Info.plist")
    let data = try PropertyListSerialization.data(fromPropertyList: originalPlist, format: .xml, options: 0)
    try data.write(to: infoPlistURL)

    try AutoSigner.rewriteCompanionReferences(
        in: watchApp,
        mainBundleID: "com.example.App.TEAM123",
        mapping: [:]
    )

    let updatedData = try Data(contentsOf: infoPlistURL)
    let updated = try #require(
        PropertyListSerialization.propertyList(from: updatedData, format: nil) as? [String: Any]
    )

    #expect(updated["WKCompanionAppBundleIdentifier"] as? String == "com.example.App.TEAM123")
    #expect(updated["CFBundleIdentifier"] as? String == "com.example.App.watchkitapp.TEAM123")
}

@Test func rewriteCompanionReferencesUpdatesWatchExtensionWKAppBundleIdentifier() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("WatchSigningTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let watchWidget = tempRoot.appendingPathComponent("WatchWidget.appex")
    try fm.createDirectory(at: watchWidget, withIntermediateDirectories: true)

    let originalPlist: [String: Any] = [
        "CFBundleIdentifier": "com.example.App.watchkitapp.widget.TEAM123",
        "NSExtension": [
            "NSExtensionPointIdentifier": "com.apple.widgetkit-extension",
            "NSExtensionAttributes": [
                "WKAppBundleIdentifier": "com.example.App.watchkitapp",
                "ExtraFlag": true,
            ] as [String: Any],
        ] as [String: Any],
    ]
    let infoPlistURL = watchWidget.appendingPathComponent("Info.plist")
    let data = try PropertyListSerialization.data(fromPropertyList: originalPlist, format: .xml, options: 0)
    try data.write(to: infoPlistURL)

    try AutoSigner.rewriteCompanionReferences(
        in: watchWidget,
        mainBundleID: "com.example.App.TEAM123",
        mapping: [
            "com.example.App": "com.example.App.TEAM123",
            "com.example.App.watchkitapp": "com.example.App.watchkitapp.TEAM123",
        ]
    )

    let updatedData = try Data(contentsOf: infoPlistURL)
    let updated = try #require(
        PropertyListSerialization.propertyList(from: updatedData, format: nil) as? [String: Any]
    )
    let nsExtension = try #require(updated["NSExtension"] as? [String: Any])
    let attributes = try #require(nsExtension["NSExtensionAttributes"] as? [String: Any])

    #expect(attributes["WKAppBundleIdentifier"] as? String == "com.example.App.watchkitapp.TEAM123")
    #expect(attributes["ExtraFlag"] as? Bool == true)
    #expect(nsExtension["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension")
}

@Test func watchRecommendedArchDistinguishesArm64AndArm64_32Models() {
    #expect(PairedWatchInfo.recommendedArch(forProductType: "Watch7,1") == "arm64")
    #expect(PairedWatchInfo.recommendedArch(forProductType: "Watch7,5") == "arm64")
    #expect(PairedWatchInfo.recommendedArch(forProductType: "Watch8,1") == "arm64")
    #expect(PairedWatchInfo.recommendedArch(forProductType: "Watch6,18") == "arm64_32")
    #expect(PairedWatchInfo.recommendedArch(forProductType: "Watch5,1") == "arm64_32")
    #expect(PairedWatchInfo.recommendedArch(forProductType: nil) == nil)
    #expect(PairedWatchInfo.recommendedArch(forProductType: "Unknown") == nil)
}

@Test func streamingZipConduitNormalizesOnlyValidPercentages() throws {
    #expect(StreamingZipConduitClient.normalizedPercent(0) == 0.0)
    #expect(StreamingZipConduitClient.normalizedPercent(1) == 0.01)
    #expect(StreamingZipConduitClient.normalizedPercent(50) == 0.5)
    #expect(StreamingZipConduitClient.normalizedPercent(100) == 1.0)
    #expect(StreamingZipConduitClient.normalizedPercent(true) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(false) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(NSNumber(value: true)) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(NSNumber(value: false)) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(NSNumber(value: 0)) == 0.0)
    #expect(StreamingZipConduitClient.normalizedPercent(NSNumber(value: 1)) == 0.01)
    #expect(StreamingZipConduitClient.normalizedPercent(-1) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(101) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(Double.nan) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(Double.infinity) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent("50") == nil)

    // Verify plist-decoded booleans are rejected while numeric 0 and 1 remain valid.
    let plistXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>BoolTrue</key><true/>
        <key>BoolFalse</key><false/>
        <key>NumZero</key><integer>0</integer>
        <key>NumOne</key><integer>1</integer>
        <key>RealOne</key><real>1.0</real>
    </dict>
    </plist>
    """
    let plist = try #require(
        PropertyListSerialization.propertyList(
            from: Data(plistXML.utf8),
            options: [],
            format: nil
        ) as? [String: Any]
    )
    #expect(StreamingZipConduitClient.normalizedPercent(plist["BoolTrue"]) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(plist["BoolFalse"]) == nil)
    #expect(StreamingZipConduitClient.normalizedPercent(plist["NumZero"]) == 0.0)
    #expect(StreamingZipConduitClient.normalizedPercent(plist["NumOne"]) == 0.01)
    #expect(StreamingZipConduitClient.normalizedPercent(plist["RealOne"]) == 0.01)
}

@Test func watchInstallerDiscoversOnlyEmbeddedWatchAppDirectories() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("WatchInstallerTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let appRoot = tempRoot.appendingPathComponent("Companion.app")
    let watchAppA = appRoot.appendingPathComponent("Watch/Alpha.app")
    let watchAppB = appRoot.appendingPathComponent("Watch/Beta.app")
    let ignoredFramework = appRoot.appendingPathComponent("Watch/Helper.framework")
    let ignoredFile = appRoot.appendingPathComponent("Watch/NotADir.app")

    for dir in [watchAppA, watchAppB, ignoredFramework] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    try Data("stub".utf8).write(to: ignoredFile)

    let discovered = WatchAppInstaller.discoverWatchApps(in: appRoot).map { $0.standardizedFileURL.path }
    #expect(discovered == [
        watchAppA.standardizedFileURL.path,
        watchAppB.standardizedFileURL.path,
    ])
}

@Test func streamingZipConduitCRC32MatchesStandardCheckValue() {
    let checkData = Data("123456789".utf8)
    #expect(StreamingZipConduitClient.crc32(of: checkData) == 0xCBF4_3926)
}

@Test func streamingZipConduitBuildsMetadataExecutableAndSymlinkEntries() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("StreamingZipTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let watchApp = tempRoot.appendingPathComponent("SampleWatch.app")
    try fm.createDirectory(at: watchApp, withIntermediateDirectories: true)

    let executableURL = watchApp.appendingPathComponent("SampleWatch")
    try Data("binary-payload".utf8).write(to: executableURL)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

    let linkURL = watchApp.appendingPathComponent("CurrentLink")
    try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "SampleWatch")

    let entries = try StreamingZipConduitClient.buildStreamingEntries(forAppAt: watchApp)
    let names = entries.map(\.name)
    #expect(names.first == "META-INF/")
    #expect(names[1] == "META-INF/com.apple.ZipMetadata.plist")
    #expect(names.contains("Payload/"))
    #expect(names.contains("Payload/SampleWatch.app/"))
    #expect(names.contains("Payload/SampleWatch.app/SampleWatch"))
    #expect(names.contains("Payload/SampleWatch.app/CurrentLink"))

    // Executable entry has non-standard mode (0o755) -> emits "SZ" extra field.
    let execEntry = try #require(entries.first { $0.name == "Payload/SampleWatch.app/SampleWatch" })
    let execHeader = execEntry.localFileHeader()
    #expect(execHeader.starts(with: Data([0x50, 0x4B, 0x03, 0x04])))
    #expect(execHeader.suffix(6).starts(with: Data([0x53, 0x5A, 0x02, 0x00])))

    // Metadata plist records total count including META-INF/ and ZipMetadata.plist itself.
    if case .bytes(let metaData) = entries[1].payload {
        let plist = try #require(
            PropertyListSerialization.propertyList(from: metaData, format: nil) as? [String: Any]
        )
        #expect(plist["Version"] as? Int == 2)
        #expect(plist["RecordCount"] as? Int == entries.count)
    } else {
        Issue.record("Expected bytes payload for ZipMetadata.plist")
    }
}

@Test func streamingZipConduitArchivePreparationHonorsCancellation() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("StreamingZipCancelTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let watchApp = tempRoot.appendingPathComponent("SampleWatch.app")
    try fm.createDirectory(at: watchApp, withIntermediateDirectories: true)
    try Data(repeating: 0xAB, count: 600 * 1024).write(
        to: watchApp.appendingPathComponent("SampleWatch")
    )

    // Pre-cancelled case.
    #expect(throws: CancellationError.self) {
        _ = try StreamingZipConduitClient.buildStreamingEntries(
            forAppAt: watchApp,
            isCancelled: { true }
        )
    }

    // Mid-scan cancellation inside fileCRC32 after reading the first 256 KiB chunk.
    let checkCount = LockIsolated(0)
    #expect(throws: CancellationError.self) {
        _ = try StreamingZipConduitClient.buildStreamingEntries(
            forAppAt: watchApp,
            isCancelled: {
                checkCount.withValue { count in
                    count += 1
                    return count >= 5
                }
            }
        )
    }
    #expect(checkCount.value == 5)
}

@Test func installerDelegateFinishUpdatesFlushesQueuedOutputBeforeCompletion() async {
    let captured = LockIsolated("")
    let output = CommandOutput { data, _, _ in
        if let text = String(data: data, encoding: .utf8) {
            captured.withValue { $0 += text }
        }
    }
    let message = "No paired Apple Watch detected; skipping direct watch install."
    await withDependencies {
        $0.out = output
    } operation: {
        let delegate = XToolInstallerDelegate()
        delegate.installerDidUpdate(toStage: message, progress: nil)
        await delegate.finishUpdates()
        output.print("\nSuccessfully installed!")
    }
    let rendered = captured.value
    let noticeRange = rendered.range(of: message)
    let completeRange = rendered.range(of: "Successfully installed!")
    #expect(noticeRange != nil)
    #expect(completeRange != nil)
    if let noticeRange, let completeRange {
        #expect(noticeRange.lowerBound < completeRange.lowerBound)
    }
}

@Test func watchInstallErrorDescribesPartialSuccessClearly() {
    let wrapped = IntegratedInstaller.WatchInstallError(
        underlyingError: WatchChannel.Error.timedOut
    )
    let description = String(describing: wrapped)
    #expect(description.contains("iPhone app installed successfully"))
    #expect(description.contains("--skip-watch"))
    #expect(description.contains("Timed out waiting for a response from Apple Watch"))
}

@Test func streamingZipConduitDetectsInstallCoordinatorConflict() {
    let conflict = StreamingZipConduitClient.Error.installFailed(
        code: "APIInternalError",
        description: "Error Domain=IXErrorDomain Code=48 \"Coordinator found ... was process-scoped\""
    )
    let other = StreamingZipConduitClient.Error.installFailed(
        code: "ApplicationVerificationFailed",
        description: "Failed to verify code signature"
    )
    #expect(conflict.isCoordinatorConflict)
    #expect(!other.isCoordinatorConflict)
}
