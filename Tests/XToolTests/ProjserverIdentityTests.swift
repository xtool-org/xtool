@testable import Projserver
import Foundation
import Dependencies
import Testing
import XCLIUtils
import XUtils

struct ProjserverIdentityTests {
    @Test
    func currentIdentityUsesConfiguredVersion() async throws {
        try await withDependencies {
            $0.projserverCommandRunner.version = .init(version: "configured", hasUncommittedChanges: false)
        } operation: {
            let identity = try await ProjserverIdentity.current()
            #expect(identity == ProjserverIdentity(
                baseVersion: "configured",
                buildEnvironment: BuildEnvironment(invokedWith: [:]).digest,
                configuration: PersistentConfiguration(invokedWith: [:]).digest,
                swift: identity.swift
            ))
        }
        try await withDependencies {
            $0.projserverCommandRunner.version = .init(version: "configured", hasUncommittedChanges: true)
        } operation: {
            let identity = try await ProjserverIdentity.current()
            #expect(identity.baseVersion == "configured")
            #expect(identity.executable != nil)
        }
    }

    @Test
    func buildEnvironmentIsPartOfIdentity() async throws {
        func identity(_ environment: [String: String]) async throws -> ProjserverIdentity {
            try await withDependencies {
                $0.projserverCommandRunner.version = .init(version: "v1", hasUncommittedChanges: false)
                $0.rawCommandEnvironment = ProcessEnvironment(variables: environment)
            } operation: {
                try await ProjserverIdentity.current()
            }
        }
        let terminal = try await identity(["PATH": "/shell/a:/usr/bin", "XTL_SIGNPOST": "1"])
        let editor = try await identity(["PATH": "/shell/b:/usr/bin"])
        let forwarded = try await identity(["XTL_ENV_FOO": "bar"])
        // variables that builds don't see don't matter
        #expect(terminal == editor)
        #expect(forwarded != terminal)
        #expect(terminal.mismatch(expected: editor) == nil)
        #expect(forwarded.mismatch(expected: terminal) == .buildEnvironment)
        #expect(ProjserverIdentity(baseVersion: "v2").mismatch(expected: terminal) == .version)
        var changedBoth = forwarded
        changedBoth.baseVersion = "v2"
        #expect(changedBoth.mismatch(expected: terminal) == .version)
    }

    @Test
    func persistentSettingsArePartOfIdentity() async throws {
        func identity(_ environment: [String: String]) async throws -> ProjserverIdentity {
            try await withDependencies {
                $0.projserverCommandRunner.version = .init(version: "v1", hasUncommittedChanges: false)
                $0.rawCommandEnvironment = ProcessEnvironment(variables: environment)
            } operation: {
                try await ProjserverIdentity.current()
            }
        }
        let plain = try await identity([:])
        #expect(try await identity(["XTL_HTTP_PROXY": "localhost:8080"]).mismatch(expected: plain) == .configuration)
        #expect(try await identity(["XTL_DISABLE_TLS_VALIDATION": "1"]).mismatch(expected: plain) == .configuration)
        #expect(try await identity(["XTL_IDLE_TIMEOUT": "60"]).mismatch(expected: plain) == .configuration)
        // settings that commands read for themselves don't matter
        #expect(try await identity(["XTL_SIGNPOST": "1", "XTL_TMPDIR": "/tmp"]) == plain)
        // the build environment takes precedence
        #expect(try await identity(["XTL_HTTP_PROXY": "localhost:8080", "HOME": "/a"]).mismatch(expected: plain) == .buildEnvironment)
    }

    #if !os(macOS)
    @Test
    func swiftIsPartOfIdentity() async throws {
        let directory = try temporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        func path(_ name: String) -> String { directory.appending(path: name).path }
        for name in ["a", "b"] {
            try FileManager.default.createDirectory(atPath: path(name), withIntermediateDirectories: true)
            let swift = path("\(name)/swift")
            #expect(FileManager.default.createFile(atPath: swift, contents: nil, attributes: [.posixPermissions: 0o755]))
        }
        try FileManager.default.createSymbolicLink(atPath: path("alias"), withDestinationPath: path("a"))
        func identity(path: String) async throws -> ProjserverIdentity {
            try await withDependencies {
                $0.projserverCommandRunner.version = .init(version: "v1", hasUncommittedChanges: false)
                $0.rawCommandEnvironment = ProcessEnvironment(variables: ["PATH": path])
            } operation: {
                try await ProjserverIdentity.current()
            }
        }
        let first = try await identity(path: "\(path("missing")):\(path("a")):\(path("b"))")
        #expect(first.swift == path("a/swift"))
        #expect(try await identity(path: path("alias")) == first)
        #expect(try await identity(path: path("b")).mismatch(expected: first) == .swift)
        #expect(try await identity(path: path("missing")).mismatch(expected: first) == .swift)
    }
    #endif

    @Test
    func cleanVersionsDoNotReadExecutableMetadata() throws {
        let missing = URL(filePath: "/does-not-exist/xtool")
        let identity = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: false, executableURL: missing)
        #expect(identity == ProjserverIdentity(baseVersion: "v1"))
        #expect(identity != ProjserverIdentity(baseVersion: "v2"))
    }

    @Test(arguments: [CommandVersion.unversioned.version, "v1"])
    func developmentBuildsDetectReplacement(baseVersion: String) throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "xtool")
        try Data("old".utf8).write(to: url)
        let before = try ProjserverIdentity(baseVersion: baseVersion, hasUncommittedChanges: true, executableURL: url)
        try Data("replacement".utf8).write(to: url, options: .atomic)
        let after = try ProjserverIdentity(baseVersion: baseVersion, hasUncommittedChanges: true, executableURL: url)
        #expect(before.executable != nil)
        #expect(before != after)
        // A captured identity survives updates to the executable on disk.
        #expect(before.executable?.size == 3)
        #expect(after.executable?.size == 11)
        #expect(try JSONDecoder().decode(ProjserverIdentity.self, from: JSONEncoder().encode(after)) == after)
    }

    @Test
    func unversionedBuildsAreDirtyAndUseMetadata() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "xtool")
        try Data("binary".utf8).write(to: url)
        let version = CommandVersion.unversioned
        #expect(version.hasUncommittedChanges)
        #expect(version.description == "unversioned-dirty")
        let unversioned = try ProjserverIdentity(
            baseVersion: version.version,
            hasUncommittedChanges: version.hasUncommittedChanges,
            executableURL: url
        )
        #expect(unversioned.baseVersion == "unversioned")
        #expect(unversioned.executable != nil)
        let clean = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: false, executableURL: url)
        let dirty = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: true, executableURL: url)
        #expect(clean != dirty)
    }

    @Test
    func symlinksFollowReplacementAndRetargeting() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appending(path: "original")
        let replacement = directory.appending(path: "replacement")
        let link = directory.appending(path: "xtool")
        try Data("original".utf8).write(to: original)
        try Data("replacement".utf8).write(to: replacement)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let before = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: true, executableURL: link)
        let direct = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: true, executableURL: original)
        #expect(before == direct)
        try Data("updated original".utf8).write(to: original, options: .atomic)
        let updated = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: true, executableURL: link)
        #expect(updated != before)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: replacement)
        let retargeted = try ProjserverIdentity(baseVersion: "v1", hasUncommittedChanges: true, executableURL: link)
        #expect(retargeted != updated)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = URL(filePath: "/tmp/xtool-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
