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

// https://github.com/xtool-org/xtool/issues/559
@Test func removesDarwinSDKWithReadOnlyDirectories() throws {
    let bundle = FileManager.default.temporaryDirectory
        .appendingPathComponent("DarwinSDKTests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("darwin.artifactbundle", isDirectory: true)
    let parent = bundle.deletingLastPathComponent()
    let outside = parent.appending(path: "outside")
    let include = bundle.appending(path: "clang/include")
    let nested = include.appending(path: "nested")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data().write(to: include.appending(path: "a.h"))
    try Data().write(to: nested.appending(path: "b.h"))
    try FileManager.default.createSymbolicLink(at: bundle.appending(path: "link"), withDestinationURL: outside)

    let readOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o555]
    for directory in [nested, include, outside] {
        try FileManager.default.setAttributes(readOnly, ofItemAtPath: directory.path)
    }
    defer {
        for directory in [outside, include, nested] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        }
        try? FileManager.default.removeItem(at: parent)
    }

    try #require(DarwinSDK(bundle: bundle)).remove()

    #expect(!FileManager.default.fileExists(atPath: bundle.path))
    // symlinks out of the bundle must not be followed
    let permissions = try FileManager.default.attributesOfItem(atPath: outside.path)[.posixPermissions] as? Int
    #expect(permissions == 0o555)
}
