import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
@testable import XKit
@testable import XToolSupport
import XUtils

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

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
    let conflictAtEnd = StreamingZipConduitClient.Error.installFailed(
        code: "APIInternalError",
        description: "Error Domain=IXErrorDomain Code=48"
    )
    let nestedConflict = StreamingZipConduitClient.Error.installFailed(
        code: "APIInternalError",
        description: "Outer IXErrorDomain Code=480; inner IXErrorDomain Code=48 (busy)"
    )
    let processScopeFallback = StreamingZipConduitClient.Error.installFailed(
        code: "APIInternalError",
        description: "Coordinator was scoped to a different process"
    )
    let code480 = StreamingZipConduitClient.Error.installFailed(
        code: "APIInternalError",
        description: "Error Domain=IXErrorDomain Code=480 \"Unrelated error\""
    )
    let code481 = StreamingZipConduitClient.Error.installFailed(
        code: "APIInternalError",
        description: "Error Domain=IXErrorDomain Code=481"
    )
    let other = StreamingZipConduitClient.Error.installFailed(
        code: "ApplicationVerificationFailed",
        description: "Failed to verify code signature"
    )
    #expect(conflict.isCoordinatorConflict)
    #expect(conflictAtEnd.isCoordinatorConflict)
    #expect(nestedConflict.isCoordinatorConflict)
    #expect(processScopeFallback.isCoordinatorConflict)
    #expect(!code480.isCoordinatorConflict)
    #expect(!code481.isCoordinatorConflict)
    #expect(!other.isCoordinatorConflict)
}

@Test func watchLockdownWritePrivateFileAtomicallyEnforces0600Permissions() throws {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("WatchPairRecordTests-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tempRoot) }

    let recordURL = tempRoot
        .appendingPathComponent("watch-pairing", isDirectory: true)
        .appendingPathComponent("WATCH-UDID.plist")
    let dirURL = recordURL.deletingLastPathComponent()

    let firstPayload = Data("first-secret-key-material".utf8)
    try WatchLockdownClient.writePrivateFileAtomically(firstPayload, to: recordURL)
    #expect(try Data(contentsOf: recordURL) == firstPayload)
    let firstPerms = try fm.attributesOfItem(atPath: recordURL.path)[.posixPermissions] as? Int
    #expect(firstPerms == 0o600)
    #expect(try fm.contentsOfDirectory(atPath: dirURL.path) == ["WATCH-UDID.plist"])

    // Replacement must also publish atomically with 0600 permissions even if the old file was looser.
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: recordURL.path)
    let secondPayload = Data("second-secret-key-material".utf8)
    try WatchLockdownClient.writePrivateFileAtomically(secondPayload, to: recordURL)
    #expect(try Data(contentsOf: recordURL) == secondPayload)
    let secondPerms = try fm.attributesOfItem(atPath: recordURL.path)[.posixPermissions] as? Int
    #expect(secondPerms == 0o600)
    #expect(try fm.contentsOfDirectory(atPath: dirURL.path) == ["WATCH-UDID.plist"])
}

@Test func watchLockdownBoundedCleanupHonorsDeadline() {
    struct TestCleanupError: Error {}

    let succeeded = WatchLockdownClient.runBoundedCleanup(timeout: 1.0) {}
    if case .succeeded = succeeded {
        // Expected.
    } else {
        Issue.record("Expected .succeeded for fast cleanup, got \(succeeded)")
    }

    let failed = WatchLockdownClient.runBoundedCleanup(timeout: 1.0) {
        throw TestCleanupError()
    }
    if case .failed = failed {
        // Expected.
    } else {
        Issue.record("Expected .failed for throwing cleanup, got \(failed)")
    }

    let releaseBlocker = DispatchSemaphore(value: 0)
    defer { releaseBlocker.signal() }

    let clock = ContinuousClock()
    let start = clock.now
    let pendingResult = WatchLockdownClient.runBoundedCleanup(timeout: 0.1) {
        _ = releaseBlocker.wait(timeout: .now() + 2.0)
    }
    let elapsed = start.duration(to: clock.now)
    if case .pending = pendingResult {
        // Expected.
    } else {
        Issue.record("Expected .pending for stalled cleanup, got \(pendingResult)")
    }
    #expect(elapsed < .seconds(1))
}

@Test func portForwardCleanupCoordinatorBlocksInFlightPortReuseAndReportsStatus() throws {
    struct TestStopError: Error {}

    let coordinator = PortForwardCleanupCoordinator()
    let queue = DispatchQueue(label: "sh.xtool.test-cleanup", attributes: .concurrent)

    // Successful stop.
    let gen1 = try #require(coordinator.beginForward(forPort: 50001))
    coordinator.commitForward(forPort: 50001, generation: gen1)
    let okResult = coordinator.stopForwards(
        [.init(remotePort: 50001, generation: gen1)],
        until: .now() + 1.0,
        queue: queue
    ) { _ in }
    if case .succeeded = okResult {} else {
        Issue.record("Expected .succeeded, got \(okResult)")
    }

    // Failing stop surfaces error instead of hiding it.
    let gen2 = try #require(coordinator.beginForward(forPort: 50001))
    coordinator.commitForward(forPort: 50001, generation: gen2)
    let failResult = coordinator.stopForwards(
        [.init(remotePort: 50001, generation: gen2)],
        until: .now() + 1.0,
        queue: queue
    ) { _ in throw TestStopError() }
    if case .failed = failResult {} else {
        Issue.record("Expected .failed, got \(failResult)")
    }

    // In-flight stop prevents reusing the same remote port until the worker finishes.
    let gen3 = try #require(coordinator.beginForward(forPort: 50001))
    coordinator.commitForward(forPort: 50001, generation: gen3)
    let enteredStop = DispatchSemaphore(value: 0)
    let releaseStop = DispatchSemaphore(value: 0)
    let batchDone = DispatchSemaphore(value: 0)
    defer { releaseStop.signal() }

    let clock = ContinuousClock()
    let start = clock.now
    let pendingResult = coordinator.stopForwards(
        [.init(remotePort: 50001, generation: gen3)],
        until: .now() + 0.1,
        queue: queue,
        onBatchComplete: { batchDone.signal() },
        stopPort: { _ in
            enteredStop.signal()
            _ = releaseStop.wait(timeout: .now() + 2.0)
        }
    )
    let elapsed = start.duration(to: clock.now)
    if case .pending = pendingResult {} else {
        Issue.record("Expected .pending, got \(pendingResult)")
    }
    #expect(elapsed < .seconds(1))
    #expect(enteredStop.wait(timeout: .now() + 1.0) == .success)

    // Same port cannot be reused while stop is in flight, while another port can.
    #expect(coordinator.beginForward(forPort: 50001) == nil)
    let otherGen = coordinator.beginForward(forPort: 50002)
    #expect(otherGen != nil)
    if let otherGen {
        coordinator.abortForward(forPort: 50002, generation: otherGen)
    }

    releaseStop.signal()
    #expect(batchDone.wait(timeout: .now() + 1.0) == .success)

    let reacquired = coordinator.beginForward(forPort: 50001)
    #expect(reacquired != nil)
    if let reacquired {
        coordinator.abortForward(forPort: 50001, generation: reacquired)
    }
}

@Test func portForwardCleanupCoordinatorCompletesDeferredForwards() throws {
    let queue = DispatchQueue(label: "sh.xtool.test-deferred-cleanup", attributes: .concurrent)
    let coordinator = PortForwardCleanupCoordinator()
    let genService = try #require(coordinator.beginForward(scope: "PHONE-A", forPort: 50010))
    coordinator.commitForward(scope: "PHONE-A", forPort: 50010, generation: genService)
    let genLockdown = try #require(coordinator.beginForward(scope: "PHONE-A", forPort: 62078))
    coordinator.commitForward(scope: "PHONE-A", forPort: 62078, generation: genLockdown)
    let enteredFirst = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let batchDone = DispatchSemaphore(value: 0)
    let stoppedPorts = LockIsolated<[UInt16]>([])
    defer { releaseFirst.signal() }

    let result = coordinator.stopForwards(
        [
            .init(scope: "PHONE-A", remotePort: 50010, generation: genService),
            .init(scope: "PHONE-A", remotePort: 62078, generation: genLockdown),
        ],
        until: .now() + 0.1,
        queue: queue,
        onBatchComplete: { batchDone.signal() },
        stopPort: { port in
            if port == 50010 {
                enteredFirst.signal()
                _ = releaseFirst.wait(timeout: .now() + 2.0)
            }
            stoppedPorts.withValue { $0.append(port) }
        }
    )
    if case .pending = result {} else {
        Issue.record("Expected .pending, got \(result)")
    }
    #expect(enteredFirst.wait(timeout: .now() + 1.0) == .success)
    releaseFirst.signal()
    #expect(batchDone.wait(timeout: .now() + 1.0) == .success)
    #expect(stoppedPorts.value == [50010, 62078])
}

@Test func portForwardCleanupCoordinatorSkipsReusedPortAcrossClients() throws {
    let queue = DispatchQueue(label: "sh.xtool.test-cross-client-cleanup", attributes: .concurrent)
    let sharedCoordinator = PortForwardCleanupCoordinator()
    let scope = "PHONE-SHARED"
    let genService = try #require(sharedCoordinator.beginForward(scope: scope, forPort: 50011))
    sharedCoordinator.commitForward(scope: scope, forPort: 50011, generation: genService)
    let genLockdownOld = try #require(sharedCoordinator.beginForward(scope: scope, forPort: 62078))
    sharedCoordinator.commitForward(scope: scope, forPort: 62078, generation: genLockdownOld)
    let enteredFirst = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let batchDone = DispatchSemaphore(value: 0)
    let stoppedPorts = LockIsolated<[UInt16]>([])
    defer { releaseFirst.signal() }

    let result = sharedCoordinator.stopForwards(
        [
            .init(scope: scope, remotePort: 50011, generation: genService),
            .init(scope: scope, remotePort: 62078, generation: genLockdownOld),
        ],
        until: .now() + 0.1,
        queue: queue,
        onBatchComplete: { batchDone.signal() },
        stopPort: { port in
            if port == 50011 {
                enteredFirst.signal()
                _ = releaseFirst.wait(timeout: .now() + 2.0)
            }
            stoppedPorts.withValue { $0.append(port) }
        }
    )
    if case .pending = result {} else {
        Issue.record("Expected .pending, got \(result)")
    }
    #expect(enteredFirst.wait(timeout: .now() + 1.0) == .success)

    // Second client on the same device reuses port 62078 and commits before worker reaches it.
    let genLockdownNew = try #require(sharedCoordinator.beginForward(scope: scope, forPort: 62078))
    #expect(genLockdownNew != genLockdownOld)
    sharedCoordinator.commitForward(scope: scope, forPort: 62078, generation: genLockdownNew)

    // A different device scope is isolated and unaffected by PHONE-SHARED's in-flight 50011 stop.
    let otherDeviceGen = sharedCoordinator.beginForward(scope: "PHONE-OTHER", forPort: 50011)
    #expect(otherDeviceGen != nil)
    if let otherDeviceGen {
        sharedCoordinator.abortForward(scope: "PHONE-OTHER", forPort: 50011, generation: otherDeviceGen)
    }

    releaseFirst.signal()
    #expect(batchDone.wait(timeout: .now() + 1.0) == .success)
    #expect(stoppedPorts.value == [50011])
}

@Test func portForwardCleanupCoordinatorRetainsOldStopWhenReplacementFails() throws {
    let queue = DispatchQueue(label: "sh.xtool.test-failed-replace-cleanup", attributes: .concurrent)
    let coordinator = PortForwardCleanupCoordinator()
    let genService = try #require(coordinator.beginForward(scope: "PHONE-B", forPort: 50012))
    coordinator.commitForward(scope: "PHONE-B", forPort: 50012, generation: genService)
    let genLockdownOld = try #require(coordinator.beginForward(scope: "PHONE-B", forPort: 62078))
    coordinator.commitForward(scope: "PHONE-B", forPort: 62078, generation: genLockdownOld)
    let enteredFirst = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let batchDone = DispatchSemaphore(value: 0)
    let stoppedPorts = LockIsolated<[UInt16]>([])
    defer { releaseFirst.signal() }

    let result = coordinator.stopForwards(
        [
            .init(scope: "PHONE-B", remotePort: 50012, generation: genService),
            .init(scope: "PHONE-B", remotePort: 62078, generation: genLockdownOld),
        ],
        until: .now() + 0.1,
        queue: queue,
        onBatchComplete: { batchDone.signal() },
        stopPort: { port in
            if port == 50012 {
                enteredFirst.signal()
                _ = releaseFirst.wait(timeout: .now() + 2.0)
            }
            stoppedPorts.withValue { $0.append(port) }
        }
    )
    if case .pending = result {} else {
        Issue.record("Expected .pending, got \(result)")
    }
    #expect(enteredFirst.wait(timeout: .now() + 1.0) == .success)

    // Attempt a replacement start that fails and aborts.
    let genFailed = try #require(coordinator.beginForward(scope: "PHONE-B", forPort: 62078))
    coordinator.abortForward(scope: "PHONE-B", forPort: 62078, generation: genFailed)

    releaseFirst.signal()
    #expect(batchDone.wait(timeout: .now() + 1.0) == .success)
    #expect(stoppedPorts.value == [50012, 62078])
}

@Test func watchLockdownCombineCleanupResultsPreservesErrorsAndPending() {
    struct DummyError: Error {}

    if case .succeeded = WatchLockdownClient.combineCleanupResults(.succeeded, .succeeded) {} else {
        Issue.record("Expected .succeeded when both cleanup steps succeed")
    }
    if case .failed = WatchLockdownClient.combineCleanupResults(.failed(DummyError()), .succeeded) {} else {
        Issue.record("Expected .failed when StopSession fails and forward stops succeed")
    }
    if case .failed = WatchLockdownClient.combineCleanupResults(.succeeded, .failed(DummyError())) {} else {
        Issue.record("Expected .failed when forward stop fails")
    }
    if case .pending = WatchLockdownClient.combineCleanupResults(.pending, .succeeded) {} else {
        Issue.record("Expected .pending when StopSession times out")
    }
    if case .pending = WatchLockdownClient.combineCleanupResults(.succeeded, .pending) {} else {
        Issue.record("Expected .pending when forward cleanup times out")
    }
}

private func readExactBounded(
    fromFD fd: Int32,
    count: Int,
    timeout: Duration = .seconds(1)
) -> [UInt8] {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    var buffer: [UInt8] = []
    buffer.reserveCapacity(count)

    while buffer.count < count {
        let remaining = clock.now.duration(to: deadline)
        guard remaining > .zero else { break }
        let remainingMs = Int32(
            max(1, min(1000, remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000))
        )
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = poll(&pfd, 1, remainingMs)
        if rc < 0 {
            if errno == EINTR { continue }
            break
        }
        if rc == 0 {
            continue
        }
        var chunk = [UInt8](repeating: 0, count: count - buffer.count)
        let received = recv(fd, &chunk, chunk.count, Int32(MSG_DONTWAIT))
        if received > 0 {
            buffer.append(contentsOf: chunk.prefix(received))
        } else if received == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            break
        }
    }
    return buffer
}

@Test func watchChannelWriteRawHandlesNonZeroStartIndexSlicesAndCancellation() throws {
    var fds: [Int32] = [-1, -1]
    #if canImport(Glibc)
    let streamSocketType = Int32(SOCK_STREAM.rawValue)
    #else
    let streamSocketType = SOCK_STREAM
    #endif
    #expect(socketpair(AF_UNIX, streamSocketType, 0, &fds) == 0)
    defer {
        if fds[0] >= 0 { _ = close(fds[0]) }
        if fds[1] >= 0 { _ = close(fds[1]) }
    }

    // 1. Slice with nonzero startIndex sends exact slice bytes without trapping; bounded receive.
    let slice = Data([10, 20, 30, 40])[1..<3]
    #expect(slice.startIndex == 1)
    let token = WatchChannel.RawCancelToken()
    try WatchChannel.writeRaw(slice, toFD: fds[0], timeoutMilliseconds: 1000, cancelToken: token)
    let received = readExactBounded(fromFD: fds[1], count: 2, timeout: .seconds(1))
    #expect(received == [20, 30])

    // 2. Blocked raw write when peer stops draining returns CancellationError promptly on cancel.
    var smallBuf: Int32 = 4096
    _ = setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))

    let flagsBefore = fcntl(fds[0], F_GETFL, 0)
    #expect(flagsBefore >= 0)

    // Transfer write-socket ownership to the worker so the test thread never closes it while in use.
    let workerFD = fds[0]
    fds[0] = -1

    let largePayload = Data(repeating: 0x5A, count: 4 * 1024 * 1024)
    let reachedBackpressure = DispatchSemaphore(value: 0)
    let writeDone = DispatchSemaphore(value: 0)
    let caughtError = LockIsolated<(any Error)?>(nil)
    let flagsAfter = LockIsolated<Int32>(-1)
    let clock = ContinuousClock()

    DispatchQueue.global(qos: .userInitiated).async {
        defer {
            flagsAfter.setValue(fcntl(workerFD, F_GETFL, 0))
            _ = close(workerFD)
            writeDone.signal()
        }
        do {
            try WatchChannel.writeRaw(
                largePayload,
                toFD: workerFD,
                timeoutMilliseconds: 30_000,
                cancelToken: token,
                onBackpressure: { reachedBackpressure.signal() }
            )
        } catch {
            caughtError.setValue(error)
        }
    }

    // Wait until the worker deterministically hits backpressure before cancelling.
    #expect(reachedBackpressure.wait(timeout: .now() + 2.0) == .success)

    let cancelStart = clock.now
    token.cancel()
    let completed = writeDone.wait(timeout: .now() + 2.0)
    let cancelElapsed = cancelStart.duration(to: clock.now)

    if completed != .success {
        // Unblock the worker via peer shutdown rather than closing workerFD from the test thread.
        if fds[1] >= 0 {
            _ = shutdown(fds[1], Int32(SHUT_RDWR))
            _ = close(fds[1])
            fds[1] = -1
        }
    }

    #expect(completed == .success)
    #expect(cancelElapsed < .seconds(1))
    #expect(caughtError.value is CancellationError)
    #expect(flagsAfter.value == flagsBefore)
}

@Test func watchTLSHandshakeOnClosedPeerReturnsErrorWithoutSIGPIPE() throws {
    let testDevicePublicKeyPEM = Data("""
    -----BEGIN PUBLIC KEY-----
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAt33xUtHdAF79Az5DJZ5Q
    7hgt32CknpwBXCRb+UKYGSP29ADPjga5DGfpJt5oLqJ7ZVKawV+mFNd+ZzfEPyNV
    8UbadaaHk1RzxJo2lRDoR4eRuryF0/eEDaYqzLA2j1lZOOe7avX4PhbD6FGYvMCe
    po8WhwcRIyr7vjrDe9E/1UDNti4TA+OGG3YSF6oS9I3mlGOh5rb9UYHHPbCON/Gy
    Vz5aFT0oYY+g37p9H4yfXBEnJOgpddQ/HnNQ+pn7fJMXqhYQZ6pTgAe2IMODc6Xq
    7M1+NlX0FwiKhnRwcIija3pT7FNaX2TfTx8jMTFvxr0cP/TsNklRLSAF5C2AxAEm
    8wIDAQAB
    -----END PUBLIC KEY-----
    """.utf8)
    let certs = try WatchLockdownClient.generatePairCertificates(
        devicePublicKeyPEM: testDevicePublicKeyPEM
    )

    var fds: [Int32] = [-1, -1]
    #if canImport(Glibc)
    let streamSocketType = Int32(SOCK_STREAM.rawValue)
    #else
    let streamSocketType = SOCK_STREAM
    #endif
    #expect(socketpair(AF_UNIX, streamSocketType, 0, &fds) == 0)
    defer {
        if fds[0] >= 0 { _ = close(fds[0]) }
        if fds[1] >= 0 { _ = close(fds[1]) }
    }

    // Close the peer immediately so SSL_connect writes into a broken socket (EPIPE).
    _ = close(fds[1])
    fds[1] = -1

    let flagsBefore = fcntl(fds[0], F_GETFL, 0)
    #expect(flagsBefore >= 0)

    do {
        _ = try WatchChannel.createTLSHandle(
            fd: fds[0],
            hostCertificatePEM: certs.hostCert,
            rootCertificatePEM: certs.rootCert,
            hostPrivateKeyPEM: certs.hostKey,
            deviceCertificatePEM: certs.deviceCert
        )
        Issue.record("Expected TLS handshake on closed socket to fail")
    } catch let error as WatchChannel.Error {
        if case .tlsHandshakeFailed = error {
            // Expected handshake error rather than SIGPIPE process termination.
        } else {
            Issue.record("Unexpected WatchChannel.Error: \(error)")
        }
    }

    let flagsAfter = fcntl(fds[0], F_GETFL, 0)
    #expect(flagsAfter == flagsBefore)
}
