import Foundation
import Testing
@testable import PackLib

@Test func swiftPMDirectoryUsesXDGConfigHome() throws {
    let directory = try DarwinSDK.swiftPMDirectory(
        environment: ["XDG_CONFIG_HOME": "/xdg/config"],
        homeDirectory: URL(fileURLWithPath: "/home/test")
    )

    #expect(directory.path == "/xdg/config/swiftpm")
}

@Test func swiftPMDirectoryFallsBackToHomeDirectory() throws {
    let directory = try DarwinSDK.swiftPMDirectory(
        environment: [:],
        homeDirectory: URL(fileURLWithPath: "/home/test")
    )

    #expect(directory.path == "/home/test/.swiftpm")
}

@Test func swiftPMDirectoryRejectsRelativeXDGConfigHome() {
    #expect(throws: StringError.self) {
        try DarwinSDK.swiftPMDirectory(
            environment: ["XDG_CONFIG_HOME": "relative/config"],
            homeDirectory: URL(fileURLWithPath: "/home/test")
        )
    }
}

@Test func temporaryDarwinSDKBundleUsesSwiftSDKsDirectory() throws {
    let configDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("DarwinSDKTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: configDirectory) }

    let environment = ["XDG_CONFIG_HOME": configDirectory.path]
    let sdksDirectory = configDirectory.appending(path: "swiftpm/swift-sdks")
    let temporaryURL = sdksDirectory.appendingPathComponent("darwin.artifactbundle.tmp", isDirectory: true)
    let installedBundle = sdksDirectory.appending(path: "darwin.artifactbundle")
    try FileManager.default.createDirectory(at: installedBundle, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: temporaryURL, withIntermediateDirectories: false)

    do {
        let temporaryBundle = try DarwinSDK.prepareTemporaryBundle(environment: environment)
        #expect(temporaryBundle.url == temporaryURL)
        #expect(!FileManager.default.fileExists(atPath: temporaryURL.path))

        try FileManager.default.createDirectory(at: temporaryBundle.url, withIntermediateDirectories: false)
        #expect(DarwinSDK(bundle: temporaryBundle.url)?.version == "develop")
    }

    #expect(!FileManager.default.fileExists(atPath: temporaryURL.path))
    #expect(FileManager.default.fileExists(atPath: installedBundle.path))
}

private func restorePermissionsAndRemove(_ url: URL) {
    let fm = FileManager.default
    var stack: [URL] = [url]
    while let current = stack.popLast() {
        guard let values = try? current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true
        else {
            continue
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: current.path)
        if let children = try? fm.contentsOfDirectory(at: current, includingPropertiesForKeys: nil) {
            stack.append(contentsOf: children)
        }
    }
    try? fm.removeItem(at: url)
}

private func populateReadOnlySDKTree(at bundleURL: URL) throws {
    let fm = FileManager.default
    let clangInclude = bundleURL.appending(
        path: "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/21/include"
    )
    let clang21 = clangInclude.deletingLastPathComponent()
    let noExecDir = bundleURL.appending(path: "Developer/ReadOnlyNoExec")

    try fm.createDirectory(at: clangInclude, withIntermediateDirectories: true)
    try fm.createDirectory(at: noExecDir, withIntermediateDirectories: true)

    let header = clangInclude.appendingPathComponent("sm4evexintrin.h")
    try Data("// header\n".utf8).write(to: header)

    let noExecFile = noExecDir.appendingPathComponent("nested.txt")
    try Data("nested\n".utf8).write(to: noExecFile)

    let versionFile = bundleURL.appendingPathComponent("darwin-sdk-version.txt")
    try Data("epoch=4\n".utf8).write(to: versionFile)

    // Apply read-only permissions bottom-up so child creation succeeds first.
    try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: header.path)
    try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: noExecFile.path)
    try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: versionFile.path)
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: clangInclude.path)
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: clang21.path)
    try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: noExecDir.path)
}

@Test func removeRemovesReadOnlyNestedDirectoriesAndFiles() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("DarwinSDKTests-\(UUID().uuidString)", isDirectory: true)
    defer { restorePermissionsAndRemove(root) }

    let bundleURL = root.appendingPathComponent("darwin.artifactbundle", isDirectory: true)
    try populateReadOnlySDKTree(at: bundleURL)

    let sdk = try #require(DarwinSDK(bundle: bundleURL))
    try sdk.remove()

    #expect(!FileManager.default.fileExists(atPath: bundleURL.path))
}

@Test func prepareTemporaryBundleRemovesStaleReadOnlyBundle() throws {
    let configDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("DarwinSDKTests-\(UUID().uuidString)", isDirectory: true)
    defer { restorePermissionsAndRemove(configDirectory) }

    let environment = ["XDG_CONFIG_HOME": configDirectory.path]
    let sdksDirectory = configDirectory.appending(path: "swiftpm/swift-sdks")
    let temporaryURL = sdksDirectory.appendingPathComponent("darwin.artifactbundle.tmp", isDirectory: true)
    try populateReadOnlySDKTree(at: temporaryURL)

    do {
        let temporaryBundle = try DarwinSDK.prepareTemporaryBundle(environment: environment)
        #expect(temporaryBundle.url == temporaryURL)
        #expect(!FileManager.default.fileExists(atPath: temporaryURL.path))

        // Also verify TemporaryBundle.deinit removes a read-only tree.
        try populateReadOnlySDKTree(at: temporaryBundle.url)
    }

    #expect(!FileManager.default.fileExists(atPath: temporaryURL.path))
}

@Test func removeDoesNotModifyExternalSymlinkTarget() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("DarwinSDKTests-\(UUID().uuidString)", isDirectory: true)
    defer { restorePermissionsAndRemove(root) }

    let externalDir = root.appendingPathComponent("external-readonly", isDirectory: true)
    let externalFile = externalDir.appendingPathComponent("keep.txt")
    try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
    try Data("intact".utf8).write(to: externalFile)
    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: externalFile.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: externalDir.path)

    let bundleURL = root.appendingPathComponent("darwin.artifactbundle", isDirectory: true)
    try populateReadOnlySDKTree(at: bundleURL)

    let symlinkURL = bundleURL.appendingPathComponent("external-link")
    try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: externalDir)
    // Lock bundle root to 0o555 after creating symlink inside it.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bundleURL.path)

    let sdk = try #require(DarwinSDK(bundle: bundleURL))
    try sdk.remove()

    #expect(!FileManager.default.fileExists(atPath: bundleURL.path))
    #expect(FileManager.default.fileExists(atPath: externalDir.path))
    #expect(FileManager.default.fileExists(atPath: externalFile.path))
    let externalPermissions = try FileManager.default
        .attributesOfItem(atPath: externalDir.path)[.posixPermissions] as? Int
    #expect(externalPermissions == 0o555)
    #expect(try Data(contentsOf: externalFile) == Data("intact".utf8))
}

@Test func removeRemovesWritableBundle() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("DarwinSDKTests-\(UUID().uuidString)", isDirectory: true)
    defer { restorePermissionsAndRemove(root) }

    let bundleURL = root.appendingPathComponent("darwin.artifactbundle", isDirectory: true)
    let nestedDir = bundleURL.appendingPathComponent("Developer", isDirectory: true)
    try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: nestedDir.appendingPathComponent("file.txt"))

    let sdk = try #require(DarwinSDK(bundle: bundleURL))
    try sdk.remove()

    #expect(!FileManager.default.fileExists(atPath: bundleURL.path))
}
