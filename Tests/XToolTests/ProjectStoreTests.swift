@testable import XToolSupport
import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
import XKit
import XUtils

struct ProjectStoreTests {
    private let directory = URL(filePath: "/workspace", directoryHint: .isDirectory)

    @Test(.timeLimit(.minutes(1)))
    func buildsOfAProjectAreExclusive() async throws {
        let store = ProjectStore()
        let active = LockIsolated(0)
        try await withThrowingTaskGroup { group in
            for index in 0..<20 {
                group.addTask {
                    // different spellings of the same directory
                    let directory = index.isMultiple(of: 2) ? directory : directory.appending(path: "../workspace")
                    try await store.withExclusiveBuild(directory: directory) {
                        #expect(active.withValue { $0 += 1; return $0 } == 1)
                        await Task.yield()
                        active.withValue { $0 -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAQueuedBuildDoesNotWaitForTheActiveBuild() async throws {
        let store = ProjectStore()
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (work, finishWork) = AsyncStream.makeStream(of: Never.self)
        defer { finishWork.finish() }
        let active = Task {
            try await store.withExclusiveBuild(directory: directory) {
                start.yield(())
                for await _ in work {}
            }
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()

        // other projects aren't blocked
        try await store.withExclusiveBuild(directory: URL(filePath: "/other")) {}

        let queued = Task {
            try await store.withExclusiveBuild(directory: directory) { Issue.record("Should have been cancelled") }
        }
        let next = Task { try await store.withExclusiveBuild(directory: directory) { "built" } }
        try await Task.sleep(for: .milliseconds(50))
        queued.cancel()
        await #expect(throws: CancellationError.self) { try await queued.value }

        // cancelling it doesn't let another build start early, or prevent it from starting later
        let built = LockIsolated(false)
        let observer = Task {
            let result = try await next.value
            #expect(result == "built")
            built.setValue(true)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!built.value)
        finishWork.finish()
        try await active.value
        try await observer.value
    }

    @Test(.timeLimit(.minutes(1)))
    func failedBuildLetsTheNextOneStart() async throws {
        let store = ProjectStore()
        struct Failure: Error {}
        await #expect(throws: Failure.self) {
            try await store.withExclusiveBuild(directory: directory) { throw Failure() }
        }
        try await store.withExclusiveBuild(directory: directory) {}
    }

    #if os(macOS)
    @Test(.requiresXcode, .timeLimit(.minutes(3)))
    func buildsWaitForTheAppToBePackaged() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectStore")
        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try makePackage(at: root)
        let store = ProjectStore()
        let events = LockIsolated<[String]>([])
        let otherBuild = LockIsolated<Task<Void, any Error>?>(nil)

        try await withDependencies {
            $0.out.write = { _, _, _ in }
            $0.shutdownRegistry = .liveValue
            $0.workingDirectory = root
            $0.projectStore = store
            $0.zipCompressor.compress = { payload, _ in
                #expect(payload.appending(path: "App.app").dirExists)
                otherBuild.setValue(Task {
                    try await store.withExclusiveBuild(directory: root) { events.withValue { $0.append("other build") } }
                })
                try await Task.sleep(for: .milliseconds(100))
                events.withValue { $0.append("packaged") }
                let archive = temporary.url.appending(path: "archive.zip")
                try Data("archive".utf8).write(to: archive)
                return archive
            }
        } operation: {
            try await DevBuildCommand.parse(["--ipa"]).run()
        }
        try await otherBuild.value?.value
        #expect(events.value == ["packaged", "other build"])
        #expect(try Data(contentsOf: root.appending(path: "xtool/App.ipa")) == Data("archive".utf8))
        await store.close()
    }

    private func makePackage(at root: URL) throws {
        let sources = root.appending(path: "Sources/App")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try Data("""
        import SwiftUI
        @main struct Main: App { var body: some Scene { WindowGroup { Text("Hello") } } }
        """.utf8).write(to: sources.appending(path: "App.swift"))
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
    #endif
}
