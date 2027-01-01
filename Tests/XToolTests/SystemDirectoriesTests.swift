import Dependencies
import Foundation
import Testing
import XCLIUtils
@testable import XToolSupport
import XUtils

#if os(Linux)
private let cacheDirectoryName = "xtool"
#else
private let cacheDirectoryName = "sh.xtool"
#endif

@Test func testsUseSafeSystemDirectories() {
    #expect(!FileManager.default.fileExists(atPath: d.systemDirectories.home.path))
    #expect(d.persistentDirectory.path.hasPrefix(d.systemDirectories.home.path))
    #expect(d.systemDirectories.caches.pathComponents.contains("xtool-tests"))
}

@Test func cacheDirectoryIsInsideCaches() {
    withDependencies {
        $0.systemDirectories.caches = URL(fileURLWithPath: "/caches")
    } operation: {
        #expect(d.cacheDirectory.path == "/caches/\(cacheDirectoryName)")
    }
}

@Test func cacheDirectoryRespectsXTLTmpdir() {
    withDependencies {
        $0.systemDirectories.caches = URL(fileURLWithPath: "/caches")
        $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": "/tmpdir"])
    } operation: {
        #expect(d.cacheDirectory.path == "/tmpdir/sh.xtool")
    }
}

@Test func relativeXTLTmpdirIsRejected() throws {
    func validate(_ value: String?) throws {
        try withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: value.map { ["XTL_TMPDIR": $0] } ?? [:])
        } operation: {
            try XTool.validateEnvironment()
        }
    }
    try validate(nil)
    try validate("")
    try validate("/tmpdir")
    for relative in ["tmpdir", "./tmpdir", "~/tmpdir"] {
        #expect(throws: Console.Error.self) { try validate(relative) }
    }
}

@Test func temporaryDirectoriesLiveInCacheDirectory() throws {
    let caches = FileManager.default.temporaryDirectory
        .appending(path: "SystemDirectoriesTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: caches) }

    let cacheDirectory = caches.appending(path: cacheDirectoryName).standardizedFileURL.path
    try withDependencies {
        $0.systemDirectories.caches = caches
    } operation: {
        let temporary = try TemporaryDirectory(name: "Overridden")
        #expect(temporary.url.standardizedFileURL.path.hasPrefix(cacheDirectory + "/"))
        #expect(temporary.url.dirExists)
    }

    // the override doesn't leak into other temporary directories
    let temporary = try TemporaryDirectory(name: "Default")
    #expect(!temporary.url.standardizedFileURL.path.hasPrefix(cacheDirectory + "/"))
    #expect(temporary.url.dirExists)
}
