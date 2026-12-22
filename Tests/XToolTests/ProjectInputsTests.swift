import Dependencies
import Foundation
import Subprocess
import Testing
import XInputTracking
import XUtils
@testable import XToolSupport

struct ProjectInputsTests {
    enum Change: Sendable, CustomTestStringConvertible {
        case create(String)
        case createDirectory(String)
        case write(String, String)
        case delete(String)
        case replaceWithDirectory(String)

        var testDescription: String {
            switch self {
            case .create(let path): "create \(path)"
            case .createDirectory(let path): "mkdir \(path)"
            case .write(let path, _): "write \(path)"
            case .delete(let path): "delete \(path)"
            case .replaceWithDirectory(let path): "replace \(path) with a directory"
            }
        }

        func apply(in root: URL) throws {
            switch self {
            case .create(let path):
                let url = root.appending(path: path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try Data().write(to: url)
            case .createDirectory(let path):
                try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
            case .write(let path, let contents):
                try Data(contents.utf8).write(to: root.appending(path: path))
            case .delete(let path):
                try FileManager.default.removeItem(at: root.appending(path: path))
            case .replaceWithDirectory(let path):
                try Change.delete(path).apply(in: root)
                try Change.createDirectory(path).apply(in: root)
            }
        }
    }

    @Test(.dependencies { $0.out.write = { _, _, _ in } }, arguments: [
        (Change.create("Sources/App/New.swift"), true),
        (.createDirectory("Sources/App/Nested"), true),
        (.delete("Sources/App/App.swift"), true),
        (.replaceWithDirectory("Sources/App/App.swift"), true),
        (.write("Package.swift", "// swift-tools-version: 6.0\nimport PackageDescription\n"), true),
        (.create("Package@swift-6.0.swift"), true),
        (.write("xtool.yml", "version: 1\norgID: org.example.changed\nskipLSP: true\n"), true),
        (.create("App.xcodeproj/project.pbxproj"), true),
        (.write("Sources/App/App.swift", "public struct Changed {}\n"), false),
        (.create("README.md"), false),
        (.create("Sources/App/.hidden"), false),
        (.create("Sources/App/Assets.xcassets/Image.png"), false),
        (.create(".build/scratch"), false),
        (.create("xtool/scratch"), false),
    ])
    func swiftPMPackage(change: Change, isRelevant: Bool) async throws {
        let temporary = try TemporaryDirectory(name: "SwiftPMInputs")
        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try makePackage(at: root)
        let snapshot = try await ProjectLoader.load(directory: root)
        #expect(snapshot.inputs.firstChange() == nil)
        try change.apply(in: root)
        let staleness = snapshot.inputs.firstChange()
        #expect((staleness != nil) == isRelevant, "\(staleness ?? "no change detected")")
    }

    @Test(.dependencies { $0.out.write = { _, _, _ in } }, arguments: [
        (Change.create("SyncFiles/New.swift"), true),
        (.create("SyncFiles/Nested/New.txt"), true),
        (.delete("SyncFiles/Notes.md"), true),
        (.replaceWithDirectory("SyncFiles/Notes.md"), true),
        (.write("Synchronized.xcodeproj/project.xcproj", "{}"), true),
        (.write("SyncFiles/Feature.swift", "// changed\n"), false),
        (.create("SyncFiles/.hidden"), false),
        (.create("SyncFiles/Feature.swift~"), false),
        (.create("NotSynchronized.swift"), false),
    ])
    func xcodeSynchronizedFolder(change: Change, isRelevant: Bool) async throws {
        let temporary = try TemporaryDirectory(name: "XcodeInputs")
        let root = temporary.url.appending(path: "Projects").resolvingSymlinksInPath()
        try FileManager.default.copyItem(at: fixtureURL("Projects"), to: root)
        try Data("""
        version: 1
        project: Synchronized.xcodeproj
        skipLSP: true

        """.utf8).write(to: root.appending(path: "xtool.yml"))
        let snapshot = try await ProjectLoader.load(directory: root)
        #expect(snapshot.inputs.firstChange() == nil)
        try change.apply(in: root)
        let staleness = snapshot.inputs.firstChange()
        #expect((staleness != nil) == isRelevant, "\(staleness ?? "no change detected")")
    }

    @Test(.dependencies { $0.out.write = { _, _, _ in } })
    func failedLoadRecordsInputs() async throws {
        let temporary = try TemporaryDirectory(name: "FailedInputs")
        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try makePackage(at: root)
        try FileManager.default.removeItem(at: root.appending(path: "Sources/App"))
        let attempt = await ProjectLoader.attempt(directory: root)
        #expect(throws: (any Error).self) { try attempt.result.get() }
        #expect(attempt.inputs.firstChange() == nil)
        // creating the missing target directory might fix the project
        try FileManager.default.createDirectory(at: root.appending(path: "Sources/App"), withIntermediateDirectories: true)
        #expect(attempt.inputs.firstChange() != nil)
    }

    enum Breakage: CaseIterable, Sendable {
        case configuration
        case manifest
        case localDependency
        case missingLocalDependency
        case infoPlist
        case xcodeProject
    }

    /// The build server only retries a failed load if a file that the load recorded changes.
    @Test(.dependencies { $0.out.write = { _, _, _ in } }, arguments: Breakage.allCases)
    func repairingFailedLoadIsRelevant(breakage: Breakage) async throws {
        let temporary = try TemporaryDirectory(name: "RepairedInputs")
        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try makePackage(at: root)
        let config = root.appending(path: "xtool.yml")
        let manifest = root.appending(path: "Package.swift")
        let file: URL
        var broken: String? = "{ this is not valid"
        switch breakage {
        case .configuration:
            file = config
        case .manifest:
            file = manifest
        case .localDependency, .missingLocalDependency:
            let dependency = root.deletingLastPathComponent().appending(path: "Dependency")
            if breakage == .localDependency { try makePackage(at: dependency) }
            let contents = try String(contentsOf: manifest, encoding: .utf8)
            try Data(contents.replacing("    targets: [", with: """
                dependencies: [.package(path: "../Dependency")],
                targets: [
            """).utf8).write(to: manifest)
            file = dependency.appending(path: "Package.swift")
            if breakage == .missingLocalDependency { broken = nil }
        case .infoPlist:
            file = root.appending(path: "Info.plist")
            broken = nil
            try Data("version: 1\norgID: org.example\nskipLSP: true\ninfoPath: Info.plist\n".utf8).write(to: config)
        case .xcodeProject:
            file = root.appending(path: "App.xcodeproj/project.pbxproj")
            broken = nil
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if let broken { try Data(broken.utf8).write(to: file) }

        let attempt = await ProjectLoader.attempt(directory: root)
        #expect(throws: (any Error).self) { try attempt.result.get() }
        #expect(attempt.inputs.firstChange() == nil)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("repaired".utf8).write(to: file)
        #expect(attempt.inputs.isAffected(by: file.path, kind: broken == nil ? .created : .changed))
        #expect(attempt.inputs.firstChange() != nil)
    }

    /// Fixing a file's permissions doesn't change whether it exists, so the failed read has to be recorded.
    @Test(
        .enabled(if: geteuid() != 0, "root can read everything"),
        .dependencies { $0.out.write = { _, _, _ in } },
        arguments: ["App.xcodeproj/project.xcproj", "App.xcodeproj/project.pbxproj", "."]
    )
    func restoringReadAccessIsRelevant(path: String) async throws {
        let temporary = try TemporaryDirectory(name: "UnreadableInputs")
        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try makePackage(at: root)
        let url = root.appending(path: path)
        if path != "." {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }
        let permissions = try #require(
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        )
        // directories can still be traversed, but not listed
        try FileManager.default.setAttributes([.posixPermissions: permissions & 0o333], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }

        let attempt = await ProjectLoader.attempt(directory: root)
        #expect(throws: (any Error).self) { try attempt.result.get() }
        #expect(attempt.inputs.firstChange() == nil)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        #expect(attempt.inputs.firstChange() != nil)
    }

    @Test
    func directoryChangesAffectTheirDescendants() {
        // editors report moving or deleting a directory as a single event
        let recorder = InputRecorder()
        recorder.recordContents("/project/Sub/App.xcodeproj/project.pbxproj", data: Data())
        let inputs = recorder.inputs
        #expect(inputs.isAffected(by: "/project/Sub", kind: .deleted))
        #expect(inputs.isAffected(by: "/project/Sub", kind: .created))
        #expect(!inputs.isAffected(by: "/project/Su", kind: .deleted))
        #expect(!inputs.isAffected(by: "/project/Sub", kind: .changed))
    }

    @Test(.timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func recordsDownloadedCheckouts() async throws {
        let temporary = try TemporaryDirectory(name: "DownloadedInputs")
        // a package that's checked out from a (local) repository, like a remote package
        let dependency = temporary.url.appending(path: "Dependency").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: dependency.appending(path: "Sources/Dependency"), withIntermediateDirectories: true
        )
        try Data("public struct Dependency {}\n".utf8)
            .write(to: dependency.appending(path: "Sources/Dependency/Dependency.swift"))
        try Data("""
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "Dependency",
            products: [.library(name: "Dependency", targets: ["Dependency"])],
            targets: [.target(name: "Dependency")]
        )
        """.utf8).write(to: dependency.appending(path: "Package.swift"))
        for arguments in [
            ["init", "-q"], ["add", "."],
            ["-c", "user.name=xtool", "-c", "user.email=xtool@example.com", "commit", "-q", "-m", "Initial"],
            ["tag", "1.0.0"],
        ] {
            _ = try await Subprocess.run(
                .name("git"), arguments: .init(["-C", dependency.path] + arguments),
                output: .discarded, error: .discarded
            ).checkSuccess()
        }

        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try makePackage(at: root)
        try Data("""
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "App",
            platforms: [.iOS(.v17)],
            products: [.library(name: "App", targets: ["App"])],
            dependencies: [.package(url: "\(dependency.absoluteString)", from: "1.0.0")],
            targets: [.target(name: "App", dependencies: ["Dependency"])]
        )
        """.utf8).write(to: root.appending(path: "Package.swift"))
        let snapshot = try await ProjectLoader.load(directory: root)
        let checkouts = snapshot.inputs.probes.keys.filter { $0.contains("/checkouts/") }
        #expect(checkouts.count == 1)
        #expect(snapshot.inputs.firstChange() == nil)
        // e.g. the scratch directory was deleted
        for checkout in checkouts {
            try FileManager.default.removeItem(atPath: checkout)
        }
        #expect(snapshot.inputs.firstChange() != nil)
    }

    private func makePackage(at root: URL) throws {
        let sources = root.appending(path: "Sources/App")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: sources.appending(path: "Assets.xcassets"), withIntermediateDirectories: true
        )
        try Data("public struct App {}\n".utf8).write(to: sources.appending(path: "App.swift"))
        try Data("""
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "App",
            platforms: [.iOS(.v17)],
            products: [.library(name: "App", targets: ["App"])],
            targets: [.target(name: "App")]
        )
        """.utf8).write(to: root.appending(path: "Package.swift"))
        try Data("version: 1\norgID: org.example\nskipLSP: true\n".utf8).write(to: root.appending(path: "xtool.yml"))
    }
}
