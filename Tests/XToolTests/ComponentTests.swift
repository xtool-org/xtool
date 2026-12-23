#if !os(macOS)
import ConcurrencyExtras
#endif
import Dependencies
import Foundation
import Testing
import XUtils
@testable import XToolSupport

@Test func swiftPMDirectoryUsesXDGConfigHome() throws {
    let directory = try withDependencies {
        $0.processEnvironment = ProcessEnvironment(variables: ["XDG_CONFIG_HOME": "/xdg/config"])
        $0.systemDirectories.home = URL(fileURLWithPath: "/home/test")
    } operation: {
        try XcodeInstallation.swiftPMDirectory()
    }

    #expect(directory.path == "/xdg/config/swiftpm")
}

@Test func swiftPMDirectoryFallsBackToHomeDirectory() throws {
    let directory = try withDependencies {
        $0.systemDirectories.home = URL(fileURLWithPath: "/home/test")
    } operation: {
        try XcodeInstallation.swiftPMDirectory()
    }

    #expect(directory.path == "/home/test/.swiftpm")
}

@Test func swiftPMDirectoryRejectsRelativeXDGConfigHome() {
    #expect(throws: StringError.self) {
        try withDependencies {
            $0.processEnvironment = ProcessEnvironment(variables: ["XDG_CONFIG_HOME": "relative/config"])
            $0.systemDirectories.home = URL(fileURLWithPath: "/home/test")
        } operation: {
            try XcodeInstallation.swiftPMDirectory()
        }
    }
}

@Test func testsDontSeeTheRealEnvironment() throws {
    #expect(try XcodeInstallation.swiftPMDirectory().path == "/nonexistent/xtool-test-home/.swiftpm")
    #expect(try XcodeInstallation.fromEnvironment() == nil)
}

private func withTemporaryHome(
    _ body: (URL) async throws -> Void
) async throws {
    let homeDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ComponentTests-\(UUID().uuidString)", isDirectory: true)
        .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: homeDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: homeDirectory) }
    try await withDependencies {
        $0.systemDirectories.home = homeDirectory
        $0.out = CommandOutput(write: { _, _, _ in })
    } operation: {
        try await body(homeDirectory)
    }
}

/// Selects Xcode with the given environment variables.
private func selectXcode(environment: [String: String] = [:]) throws -> XcodeInstallation? {
    try withDependencies {
        $0.processEnvironment.variables = { environment }
    } operation: {
        try XcodeInstallation.selected()
    }
}

/// Creates a minimal fake Xcode.app at `app`.
private func makeFakeXcode(at app: URL, version: String = "26.1") throws {
    let contents = app.appending(path: "Contents")
    for platform in ["iPhoneOS", "iPhoneSimulator", "MacOSX"] {
        try FileManager.default.createDirectory(
            at: contents.appending(path: "Developer/Platforms/\(platform).platform/Developer/SDKs/\(platform)26.1.sdk"),
            withIntermediateDirectories: true
        )
    }
    try Data("<plist/>".utf8).write(to: contents.appending(path: "Info.plist"))
    let versionPlist = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleShortVersionString": version, "ProductBuildVersion": "17B1"],
        format: .xml,
        options: 0
    )
    try versionPlist.write(to: contents.appending(path: "version.plist"))
    // not one of the children we retain
    try FileManager.default.createDirectory(at: contents.appending(path: "Applications"), withIntermediateDirectories: true)
}

// MARK: - Xcode selection

@Test func xcodeComponentReturnsNilWhenNotInstalled() async throws {
    try await withTemporaryHome { home in
        let xcode = try selectXcode()
        #expect(xcode == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".config/xtool").path))
    }
}

@Test func xcodeFromEnvironment() async throws {
    try await withTemporaryHome { home in
        let app = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: app)

        let xcode = try #require(try selectXcode(environment: ["XTL_XCODE_APP": app.path]))
        #expect(xcode.source == .environment)
        #expect(xcode.app.path == app.path)
        #expect(xcode.developerDirectory.path == app.appending(path: "Contents/Developer").path)
        #expect(xcode.version == "26.1 (17B1)")
    }
}

@Test(arguments: ["nope", "Xcode.app/Contents/Developer"])
func invalidXcodeAppThrows(path: String) async throws {
    try await withTemporaryHome { home in
        try makeFakeXcode(at: home.appending(path: "Xcode.app"))
        #expect(throws: Console.Error.self) {
            try selectXcode(environment: ["XTL_XCODE_APP": home.appending(path: path).path])
        }
    }
}

// MARK: - Xcode installation

@Test(arguments: [XcodeInstaller.Method.copy, .hardlink, .symlink])
func installsXcodeFromApp(method: XcodeInstaller.Method) async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Xcode-beta.app")
        try makeFakeXcode(at: source)

        let installed = try await XcodeInstaller(input: .app(source), method: method).install()
        let app = XcodeInstallation.componentApp
        #expect(app.path == home.appending(path: ".config/xtool/components/xcode/Xcode.app").path)
        #expect(installed.source == .component)
        #expect(installed.version == "26.1 (17B1)")
        #expect(installed.developerDirectory.appending(path: "Platforms/iPhoneOS.platform").dirExists)

        let symlinkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: app.path)
        switch method {
        case .symlink:
            #expect(symlinkTarget == source.path)
        case .copy, .hardlink:
            #expect(symlinkTarget == nil)
            // only the necessary bits are retained
            #expect(!app.appending(path: "Contents/Applications").dirExists)
        }

        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".config/xtool/components/xcode.tmp").path))

        // uninstalling never touches the source
        #expect(try XcodeInstallation.uninstallComponent())
        #expect(!XcodeInstallation.componentApp.fileOrSymlinkExists)
        #expect(source.appending(path: "Contents/Developer/Platforms").dirExists)
        #expect(try !XcodeInstallation.uninstallComponent())
    }
}

@Test func installingXcodeReplacesExistingInstallation() async throws {
    try await withTemporaryHome { home in
        let first = home.appending(path: "First.app")
        let second = home.appending(path: "Second.app")
        try makeFakeXcode(at: first, version: "1.0")
        try makeFakeXcode(at: second, version: "2.0")

        try await XcodeInstaller(input: .app(first), method: .symlink).install()
        let installed = try await XcodeInstaller(input: .app(second), method: .copy).install()
        #expect(installed.version == "2.0 (17B1)")
        #expect(first.appending(path: "Contents/Developer").dirExists)
    }
}

@Test func linkingXIPIsRejected() async throws {
    try await withTemporaryHome { home in
        let xip = home.appending(path: "Xcode.xip")
        try Data("xar!".utf8).write(to: xip)
        let input = try XcodeInstaller.Input(path: xip.path)
        await #expect(throws: Console.Error.self) {
            try await XcodeInstaller(input: input, method: .symlink).install()
        }
        #expect(!XcodeInstallation.componentApp.fileOrSymlinkExists)
    }
}

// MARK: - Migration

@Test(arguments: ["darwin.xtoolsdk", "swiftpm", "xdg"])
func migratesLegacyXcode(location: String) async throws {
    try await withTemporaryHome { home in
        let environment = location == "xdg" ? ["XDG_CONFIG_HOME": home.appending(path: "xdg").path] : [:]
        let legacyBundle = location == "darwin.xtoolsdk"
            ? home.appending(path: ".config/xtool/darwin.xtoolsdk")
            : try withDependencies {
                $0.processEnvironment.variables = { environment }
            } operation: {
                try XcodeInstallation.swiftPMDirectory()
            }.appending(path: "swift-sdks/darwin.artifactbundle")
        try makeFakeXcode(at: legacyBundle.appending(path: "Xcode.app"))
        let toolset = legacyBundle.appending(path: "toolset/bin")
        try FileManager.default.createDirectory(at: toolset, withIntermediateDirectories: true)

        for _ in 0..<2 {
            let xcode = try #require(try selectXcode(environment: environment))
            #expect(xcode.source == .component)
            #expect(xcode.developerDirectory.path == home.appending(
                path: ".config/xtool/components/xcode/Xcode.app/Contents/Developer"
            ).path)
            #expect(xcode.version == "26.1 (17B1)")
        }
        #expect(!FileManager.default.fileExists(atPath: legacyBundle.path))
    }
}

@Test func implicitMigrationUsesTestHome() async throws {
    try await withTemporaryHome { home in
        let legacy = home.appending(path: ".swiftpm/swift-sdks/darwin.artifactbundle")

        // uninstalling removes legacy installations too
        try makeFakeXcode(at: legacy.appending(path: "Xcode.app"), version: "legacy")
        #expect(try XcodeInstallation.uninstallComponent())
        #expect(!legacy.fileOrSymlinkExists)

        // installing supersedes them
        try makeFakeXcode(at: legacy.appending(path: "Xcode.app"), version: "legacy")
        let source = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: source)
        let installed = try await XcodeInstaller(input: .app(source)).install()
        #expect(installed.version == "26.1 (17B1)")
        #expect(!legacy.fileOrSymlinkExists)
    }
}

@Test func migrationPrefersXtoolDirectory() async throws {
    try await withTemporaryHome { home in
        let newer = home.appending(path: ".config/xtool/darwin.xtoolsdk")
        let older = home.appending(path: ".swiftpm/swift-sdks/darwin.artifactbundle")
        try makeFakeXcode(at: newer.appending(path: "Xcode.app"), version: "new")
        try makeFakeXcode(at: older.appending(path: "Xcode.app"), version: "old")

        let xcode = try #require(try selectXcode())
        #expect(xcode.version == "new (17B1)")
        #expect(FileManager.default.fileExists(atPath: older.path))
    }
}

@Test func migrationIgnoresBundlesWithoutXcode() async throws {
    try await withTemporaryHome { home in
        let legacy = home.appending(path: ".config/xtool/darwin.xtoolsdk")
        try FileManager.default.createDirectory(at: legacy.appending(path: "toolset"), withIntermediateDirectories: true)
        let xcode = try selectXcode()
        #expect(xcode == nil)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }
}

// MARK: - Darwin toolchain

@Test func darwinToolchainStatus() async throws {
    try await withTemporaryHome { _ in
        #expect(DarwinToolchain.installed() == nil)

        let root = DarwinToolchain.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // no version file: incomplete install
        #expect(DarwinToolchain.installed() == nil)

        try Data("old\n".utf8).write(to: DarwinToolchain.versionFile(in: root))
        let outdated = try #require(DarwinToolchain.installed())
        #expect(outdated.version == "old")
        #expect(!outdated.isUpToDate)
        #expect(outdated.binDirectory.path.hasSuffix(".config/xtool/components/darwin-toolchain/bin"))

        try Data("\(DarwinToolchain.currentVersion)\n".utf8).write(to: DarwinToolchain.versionFile(in: root))
        #expect(try #require(DarwinToolchain.installed()).isUpToDate)

        // an up-to-date toolchain is used as is
        #expect(try await DarwinToolchain.current().root.path == root.path)

        try FileManager.default.removeItem(at: root)
        #expect(DarwinToolchain.installed() == nil)
    }
}

// MARK: - Extraction

@Test func extractRefusesToOverwriteExistingXcode() async throws {
    try await withTemporaryHome { home in
        let xip = home.appending(path: "Xcode.xip")
        try Data("xar!".utf8).write(to: xip)
        let existing = home.appending(path: "out/Xcode.app")
        try makeFakeXcode(at: existing)

        await #expect(throws: Console.Error.self) {
            try await XcodeInstaller.extractXcode(fromXIP: xip, to: existing)
        }
        #expect(existing.appending(path: "Contents/Developer/Platforms").dirExists)
        #expect(!home.appending(path: "out/Xcode.app.tmp").fileOrSymlinkExists)
    }
}

@Test func failedExtractionCleansUp() async throws {
    try await withTemporaryHome { home in
        let xip = home.appending(path: "Xcode.xip")
        // valid magic, garbage after
        try Data("xar!".utf8 + Array(repeating: 0, count: 64)).write(to: xip)
        let output = home.appending(path: "out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: output.appending(path: "unrelated.txt"))
        // stale staging directory from an interrupted run
        try FileManager.default.createDirectory(at: output.appending(path: "Xcode.app.tmp"), withIntermediateDirectories: true)

        await #expect(throws: (any Error).self) {
            try await XcodeInstaller.extractXcode(fromXIP: xip, to: output.appending(path: "Xcode.app"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == ["unrelated.txt"])
    }
}

@Test func prepareCommandRejectsApp() async throws {
    try await withTemporaryHome { home in
        let app = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: app)
        let output = home.appending(path: "out")
        await #expect(throws: Console.Error.self) {
            let command = try XcodePrepareCommand.parse([app.path, output.path])
            try await command.run()
        }
        #expect(!output.fileOrSymlinkExists)
    }
}

// MARK: - Darwin toolchain installation

/// Creates a fake Darwin toolchain with the given version, installed by default.
@discardableResult
private func makeFakeDarwinToolchain(
    at root: URL = DarwinToolchain.directory,
    version: String = DarwinToolchain.currentVersion
) throws -> DarwinToolchain {
    try FileManager.default.createDirectory(at: root.appending(path: "bin"), withIntermediateDirectories: true)
    try Data("tool".utf8).write(to: root.appending(path: "bin/xtool-emulate-tool"))
    try FileManager.default.createSymbolicLink(
        atPath: root.appending(path: "bin/strip").path,
        withDestinationPath: "xtool-emulate-tool"
    )
    try Data("\(version)\n".utf8).write(to: DarwinToolchain.versionFile(in: root))
    return try #require(DarwinToolchain(root: root))
}

@Test func noDarwinToolchainIsBundledWithDevBuilds() throws {
    // only Linux/build.sh adds it
    #expect(DarwinToolchain.bundled() == nil)
    // tests run in debug, which falls back to downloading
    #expect(try DarwinToolchain.usableBundled() == nil)
}

@Test func darwinToolchainIsInstalledByCopying() async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "darwin-toolchain")
        let toolchain = try makeFakeDarwinToolchain(at: source)

        // replaces any existing installation
        try makeFakeDarwinToolchain(version: "old")
        let installed = try await toolchain.install()
        #expect(installed.isUpToDate)
        #expect(installed.root.path == DarwinToolchain.directory.path)
        let strip = try FileManager.default.destinationOfSymbolicLink(atPath: installed.binDirectory.appending(path: "strip").path)
        #expect(strip == "xtool-emulate-tool")
        #expect(!FileManager.default.fileExists(atPath: DarwinToolchain.directory.path + ".tmp"))
        // the source is left alone
        #expect(DarwinToolchain(root: source)?.isUpToDate == true)
    }
}

@Test func darwinToolchainVersionIncludesArch() {
    #expect(DarwinToolchain.version(for: .aarch64) != DarwinToolchain.version(for: .x86_64))
    #expect(DarwinToolchain.version(for: .aarch64).hasSuffix("arch=aarch64"))
}

@Test func exportRefusesToOverwrite() async throws {
    try await withTemporaryHome { home in
        let output = home.appending(path: "output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: output.appending(path: "file.txt"))

        await #expect(throws: Console.Error.self) {
            try await DarwinToolchain.export(arch: .host, to: output)
        }
        #expect(try Data(contentsOf: output.appending(path: "file.txt")) == Data("keep".utf8))
    }
}

// MARK: - Slim Xcode

@Test func slimXcodeMatching() {
    func match(_ path: String) -> SlimXcode.Match {
        SlimXcode.match(path.split(separator: "/").map(String.init))
    }
    let lib = "Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib"
    let platform = "Contents/Developer/Platforms/iPhoneOS.platform"

    #expect(match("") == .some)
    #expect(match("Contents") == .some)
    #expect(match("Contents/Info.plist") == .all)
    #expect(match(SlimXcode.markerPath) == .all)
    #expect(match("Contents/version.plist") == .all)
    #expect(match("Contents/Applications") == .none)
    #expect(match("Contents/Developer/usr") == .none)
    #expect(match("Contents/Developer/Toolchains") == .some)
    #expect(match("Contents/Developer/Toolchains/Other.xctoolchain") == .none)
    #expect(match("\(lib)/clang") == .all)
    #expect(match("\(lib)/clang/21/lib/darwin") == .all)
    #expect(match("\(lib)/swift") == .some)
    // a symlink to ../clang/<version>
    #expect(match("\(lib)/swift/clang") == .some)
    #expect(match("\(lib)/swift/iphoneos") == .some)
    #expect(match("\(lib)/swift/iphoneos/Swift.swiftmodule") == .all)
    #expect(match("\(lib)/swift/iphoneos/prebuilt-modules") == .none)
    #expect(match("\(lib)/swift/iphoneos/prebuilt-modules/26.1/Foo.swiftmodule") == .none)
    #expect(match("\(lib)/swift_static/iphoneos") == .all)
    #expect(match("\(lib)/libLTO.dylib") == .none)
    #expect(match("Contents/Developer/Platforms/WatchOS.platform") == .none)
    #expect(match(platform) == .some)
    #expect(match("\(platform)/Info.plist") == .all)
    #expect(match("\(platform)/version.plist") == .all)
    #expect(match("\(platform)/usr") == .none)
    #expect(match("\(platform)/Developer/SDKs/iPhoneOS26.1.sdk") == .all)
    #expect(match("\(platform)/Developer/Library/Frameworks/XCTest.framework") == .all)
    #expect(match("\(platform)/Developer/Library/Xcode") == .none)
    #expect(match("\(platform)/Developer/usr/lib/libXCTestSwiftSupport.dylib") == .all)
    #expect(match("\(platform)/Developer/usr/bin") == .none)
}

/// Adds files to a fake Xcode that slim installations should or shouldn't retain.
private func addSlimTestFiles(to app: URL) throws {
    let developer = app.appending(path: "Contents/Developer")
    let swift = developer.appending(path: "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift")
    for directory in [
        "Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/21/lib",
        "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/prebuilt-modules/26.1",
        "Toolchains/XcodeDefault.xctoolchain/usr/bin",
        "Platforms/WatchOS.platform/Developer/SDKs/WatchOS26.1.sdk",
        "Platforms/iPhoneOS.platform/Developer/Library/Xcode",
    ] {
        try FileManager.default.createDirectory(at: developer.appending(path: directory), withIntermediateDirectories: true)
    }
    for file in [
        "Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/21/lib/libclang_rt.a",
        "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/libswiftCore.tbd",
        "Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/prebuilt-modules/26.1/Foo.swiftmodule",
        "Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend",
        "Platforms/iPhoneOS.platform/version.plist",
        "Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.1.sdk/SDKSettings.plist",
        "Platforms/iPhoneOS.platform/Developer/Library/Xcode/Junk",
    ] {
        try Data().write(to: developer.appending(path: file))
    }
    try FileManager.default.createSymbolicLink(
        atPath: swift.appending(path: "clang").path,
        withDestinationPath: "../clang/21"
    )
}

/// Checks that `app` only contains what slim installations should retain.
private func expectSlim(_ app: URL) throws {
    let developer = app.appending(path: "Contents/Developer")
    let lib = developer.appending(path: "Toolchains/XcodeDefault.xctoolchain/usr/lib")
    #expect(app.appending(path: "Contents/Info.plist").fileOrSymlinkExists)
    #expect(app.appending(path: "Contents/version.plist").fileOrSymlinkExists)
    #expect(!app.appending(path: "Contents/Applications").fileOrSymlinkExists)
    #expect(lib.appending(path: "clang/21/lib/libclang_rt.a").fileOrSymlinkExists)
    #expect(lib.appending(path: "swift/iphoneos/libswiftCore.tbd").fileOrSymlinkExists)
    #expect(!lib.appending(path: "swift/iphoneos/prebuilt-modules").fileOrSymlinkExists)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: lib.appending(path: "swift/clang").path) == "../clang/21")
    #expect(lib.appending(path: "swift/clang/lib/libclang_rt.a").fileOrSymlinkExists)
    #expect(!developer.appending(path: "Toolchains/XcodeDefault.xctoolchain/usr/bin").fileOrSymlinkExists)
    #expect(!developer.appending(path: "Platforms/WatchOS.platform").fileOrSymlinkExists)
    let iPhoneOS = developer.appending(path: "Platforms/iPhoneOS.platform")
    #expect(iPhoneOS.appending(path: "version.plist").fileOrSymlinkExists)
    #expect(iPhoneOS.appending(path: "Developer/SDKs/iPhoneOS26.1.sdk/SDKSettings.plist").fileOrSymlinkExists)
    #expect(!iPhoneOS.appending(path: "Developer/Library/Xcode").fileOrSymlinkExists)
}

@Test(arguments: [XcodeInstaller.Method.copy, .hardlink])
func installsSlimXcodeFromApp(method: XcodeInstaller.Method) async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: source)
        try addSlimTestFiles(to: source)

        let installed = try await XcodeInstaller(input: .app(source), method: method, slim: true).install()
        #expect(installed.slimVersion == SlimXcode.version)
        #expect(installed.version == "26.1 (17B1)")
        try expectSlim(installed.app)

        // the source is untouched
        #expect(source.appending(path: "Contents/Developer/Platforms/WatchOS.platform").dirExists)

        // a non-slim reinstall drops the marker
        let full = try await XcodeInstaller(input: .app(source), method: method).install()
        #expect(full.slimVersion == nil)
        #expect(full.app.appending(path: "Contents/Developer/Platforms/WatchOS.platform").dirExists)
    }
}

@Test(arguments: [false, true])
func allPlatformsXcodeIncludesOptionalSDKs(fromEnvironment: Bool) async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Source.app")
        try makeFakeXcode(at: source)
        let dev = source.appending(path: "Contents/Developer")
        // Dangling optional symlinks and regular files must not count as installed SDKs.
        let bogusWatch = dev.appending(path: "Platforms/WatchOS.platform/Developer/SDKs")
        try FileManager.default.createDirectory(at: bogusWatch, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: bogusWatch.appending(path: "WatchOS.sdk").path,
            withDestinationPath: "/nonexistent/WatchOS.sdk"
        )
        let bogusTV = dev.appending(path: "Platforms/AppleTVOS.platform/Developer/SDKs")
        try FileManager.default.createDirectory(at: bogusTV, withIntermediateDirectories: true)
        try Data("not a dir".utf8).write(to: bogusTV.appending(path: "AppleTVOS26.1.sdk"))
        #expect(try XcodeInstaller.validate(developerDirectory: dev, quiet: true).count == 3)
        try FileManager.default.removeItem(at: bogusWatch.appending(path: "WatchOS.sdk"))
        try FileManager.default.removeItem(at: bogusTV.appending(path: "AppleTVOS26.1.sdk"))
        let optional = [
            ("AppleTVOS", "26.1.1"), ("AppleTVSimulator", "26.1"), ("WatchOS", ""),
            ("WatchSimulator", "26.1"), ("XROS", "26.1"), ("XRSimulator", "26.1"),
        ]
        for (platform, version) in optional {
            let path = "Platforms/\(platform).platform/Developer/SDKs/\(platform)\(version).sdk"
            try FileManager.default.createDirectory(at: dev.appending(path: path), withIntermediateDirectories: true)
        }
        let app = home.appending(path: "Xcode.app")
        let args = ["--slim", source.path, home.path] + (fromEnvironment ? [] : ["--all-platforms"])
        let command = try XcodePrepareCommand.parse(args)
        try await withDependencies {
            $0.processEnvironment.variables = { fromEnvironment ? ["XTL_ALL_PLATFORMS": "1"] : [:] }
        } operation: {
            try await command.run()
        }
        let sdks = try XcodeInstaller.validate(developerDirectory: app.appending(path: "Contents/Developer"), quiet: true)
        let required = ["iPhoneOS26.1.sdk", "iPhoneSimulator26.1.sdk", "MacOSX26.1.sdk"]
        #expect(sdks == required + optional.map { "\($0.0)\($0.1).sdk" })
        #if !os(macOS)
        let output = LockIsolated("")
        try await withDependencies {
            $0.processEnvironment.variables = { ["XTL_XCODE_APP": app.path] }
            $0.out.write = { data, _, _ in output.withValue { $0 += String(decoding: data, as: UTF8.self) } }
        } operation: {
            try await XcodeStatusCommand().run()
        }
        for sdk in sdks {
            #expect(output.value.contains("- \(sdk)\n"))
        }
        #endif
    }
}

@Test func pruningTrimsXcode() async throws {
    try await withTemporaryHome { home in
        let app = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: app)
        try addSlimTestFiles(to: app)
        try XcodeInstaller.prune(app, path: [])
        try expectSlim(app)
    }
}

@Test func slimSymlinkIsRejected() async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: source)
        await #expect(throws: Console.Error.self) {
            try await XcodeInstaller(input: .app(source), method: .symlink, slim: true).install()
        }
        #expect(!XcodeInstallation.componentApp.fileOrSymlinkExists)
    }
}

/// Creates a slim copy of a fake Xcode at `app`, returning the full copy it was created from.
@discardableResult
private func makeFakeSlimXcode(at app: URL, home: URL) async throws -> URL {
    let full = home.appending(path: "Full-\(UUID().uuidString).app")
    try makeFakeXcode(at: full)
    try addSlimTestFiles(to: full)
    try await XcodeInstaller(input: .app(full), slim: true).export(to: app)
    return full
}

@Test(arguments: ["0", "\(SlimXcode.version + 1)", "garbage"])
func incompatibleSlimXcodeIsRejected(version: String) async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Xcode.app")
        let full = try await makeFakeSlimXcode(at: source, home: home)
        try await XcodeInstaller(input: .app(source), method: .copy).install()

        let marker = #"{"version": \#(version)}"#
        for app in [source, XcodeInstallation.componentApp] {
            try Data(marker.utf8).write(to: app.appending(path: SlimXcode.markerPath))
        }

        #expect(throws: Console.Error.self) {
            try selectXcode()
        }
        #expect(throws: Console.Error.self) {
            try selectXcode(environment: ["XTL_XCODE_APP": source.path])
        }
        // a full copy in the environment takes precedence over the component
        let fromEnvironment = try #require(try selectXcode(environment: ["XTL_XCODE_APP": full.path]))
        #expect(fromEnvironment.slimVersion == nil)

        // we can't add back what's missing, so incompatible slim copies can't be installed
        for method in XcodeInstaller.Method.allCases {
            for slim in [false, true] where !(slim && method == .symlink) {
                await #expect(throws: Console.Error.self) {
                    try await XcodeInstaller(input: .app(source), method: method, slim: slim).install()
                }
            }
        }
        await #expect(throws: Console.Error.self) {
            try await XcodeInstaller(input: .app(source), slim: true).export(to: home.appending(path: "out/Xcode.app"))
        }
        #expect(!home.appending(path: "out/Xcode.app").fileOrSymlinkExists)
    }
}

@Test(arguments: [XcodeInstaller.Method.copy, .hardlink, .symlink])
func installsSlimCopyOfXcode(method: XcodeInstaller.Method) async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Slim/Xcode.app")
        try await makeFakeSlimXcode(at: source, home: home)
        let sourceMarker = try Data(contentsOf: source.appending(path: SlimXcode.markerPath))

        // slim copies stay slim, even without --slim
        let installed = try await XcodeInstaller(input: .app(source), method: method).install()
        #expect(installed.slimVersion == SlimXcode.version)
        try expectSlim(installed.app)

        if method != .symlink {
            // re-slimming a slim copy is a no-op
            let reinstalled = try await XcodeInstaller(input: .app(source), method: method, slim: true).install()
            #expect(reinstalled.slimVersion == SlimXcode.version)
            try expectSlim(reinstalled.app)
        }
        #expect(try Data(contentsOf: source.appending(path: SlimXcode.markerPath)) == sourceMarker)
    }
}

@Test func prepareCommandCreatesSlimCopy() async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Full.app")
        try makeFakeXcode(at: source)
        try addSlimTestFiles(to: source)
        let output = home.appending(path: "out")

        let command = try XcodePrepareCommand.parse(["--slim", source.path, output.path])
        try await command.run()
        let app = output.appending(path: "Xcode.app")
        try expectSlim(app)
        #expect(SlimXcode.marker(app: app) == SlimXcode.Marker(version: SlimXcode.version))
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == ["Xcode.app"])

        // doesn't overwrite
        await #expect(throws: Console.Error.self) {
            try await XcodePrepareCommand.parse(["--slim", source.path, output.path]).run()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == ["Xcode.app"])

        // usable via the environment
        let xcode = try #require(try selectXcode(environment: ["XTL_XCODE_APP": app.path]))
        #expect(xcode.slimVersion == SlimXcode.version)
        #expect(xcode.version == "26.1 (17B1)")
    }
}

@Test(arguments: [false, true])
func migratesLegacySlimXcode(slim: Bool) async throws {
    try await withTemporaryHome { home in
        let legacyBundle = home.appending(path: ".config/xtool/darwin.xtoolsdk")
        try makeFakeXcode(at: legacyBundle.appending(path: "Xcode.app"))
        if slim {
            try Data().write(to: legacyBundle.appending(path: "slim-marker"))
            #expect(throws: Console.Error.self) {
                try selectXcode()
            }
            #expect(SlimXcode.marker(app: XcodeInstallation.componentApp) == SlimXcode.Marker(version: 0))
        } else {
            let xcode = try #require(try selectXcode())
            #expect(xcode.slimVersion == nil)
        }
        #expect(!legacyBundle.fileOrSymlinkExists)
    }
}

// MARK: - Xcode version

@Test(arguments: [
    ("27.2", "27B52", ["XCODE_VERSION_MAJOR": "2700", "XCODE_VERSION_MINOR": "2720", "XCODE_VERSION_ACTUAL": "2720"]),
    ("9.4.1", "9F2000", ["XCODE_VERSION_MAJOR": "0900", "XCODE_VERSION_MINOR": "0940", "XCODE_VERSION_ACTUAL": "0941"]),
    ("26", nil, ["XCODE_VERSION_MAJOR": "2600", "XCODE_VERSION_MINOR": "2600", "XCODE_VERSION_ACTUAL": "2600"]),
    ("26.beta", "17A5241e", [:]),
] as [(String, String?, [String: String])])
func xcodeVersionBuildSettings(shortVersion: String, build: String?, expected: [String: String]) {
    var expected = expected
    if let build { expected["XCODE_PRODUCT_BUILD_VERSION"] = build }
    let info = XcodeInstallation.VersionInfo(shortVersion: shortVersion, productBuildVersion: build)
    #expect(info.buildSettings == expected)
}
