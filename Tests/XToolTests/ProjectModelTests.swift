import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
import XUtils
@testable import XToolSupport

struct ProjectModelTests {
    @Test(.timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func reusesSnapshotsUntilInputsChange() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let root = try makePackage(in: temporary.url)
        let model = ProjectModel(directory: root)
        defer { Task { await model.close() } }

        // concurrent requests share one load
        async let first = model.snapshot()
        async let second = model.snapshot()
        let (a, b) = try await (first, second)
        #expect(a.generation == 1)
        #expect(b.generation == 1)

        #expect(try await model.snapshot().generation == 1)
        try Data().write(to: root.appending(path: "README.md"))
        #expect(try await model.snapshot().generation == 1)

        try Data("struct Added {}\n".utf8).write(to: root.appending(path: "Sources/App/Added.swift"))
        #expect(try await model.snapshot().generation == 2)
    }

    @Test(.timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func regeneratesDeletedFiles() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let root = try makePackage(in: temporary.url)
        try Data("version: 1\norgID: org.example\ninfoPath: App.plist\n".utf8).write(to: root.appending(path: "xtool.yml"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "42"], format: .xml, options: 0)
            .write(to: root.appending(path: "App.plist"))
        let model = ProjectModel(directory: root)
        defer { Task { await model.close() } }
        #expect(try await model.snapshot().generation == 1)
        // generating files isn't a change in itself
        #expect(try await model.snapshot().generation == 1)

        // the PIF refers to these
        let output = root.appending(path: "xtool")
        let generated = [".xtool-tmp/empty.c", ".xtool-tmp/App-App/Info.plist"].map { output.appending(path: $0) }
        for (generation, deleted) in zip(2..., [output] + generated) {
            try FileManager.default.removeItem(at: deleted)
            #expect(await model.isAffected(by: [(deleted.path, .deleted)]))
            #expect(try await model.snapshot().generation == generation)
            for file in generated { #expect(FileManager.default.fileExists(atPath: file.path), "\(file.path)") }
        }
    }

    @Test(.timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func keepsLastSnapshotWhenReloadFails() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let root = try makePackage(in: temporary.url)
        let model = ProjectModel(directory: root)
        defer { Task { await model.close() } }
        // only the latest update is buffered
        var updates = await model.updates().makeAsyncIterator()

        #expect(try await model.snapshot().generation == 1)
        guard case .loaded = await updates.next() else {
            Issue.record("Expected a loaded update")
            return
        }
        try Data("this is not swift".utf8).write(to: root.appending(path: "Package.swift"))
        await #expect(throws: (any Error).self) { try await model.snapshot() }
        #expect(await model.lastSnapshot?.generation == 1)
        guard case .failed = await updates.next() else {
            Issue.record("Expected a failed update")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func cancelledReloadsAreForgotten() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let root = try makePackage(in: temporary.url)
        let gate = ToolchainGate()
        let model = withDependencies {
            $0.toolchainProvider = gate.provider
        } operation: {
            ProjectModel(directory: root)
        }
        defer { Task { await model.close() } }

        /// Cancels a reload, and calls `body` before the reload finishes.
        func withCancelledReload<R: Sendable>(_ body: @escaping @Sendable () async throws -> R) async throws -> R {
            gate.close()
            let abandoned = Task { try await withDependencies(from: model) { try await model.snapshot() } }
            await gate.waitUntilReached()
            abandoned.cancel()
            await gate.waitUntilCancelled()
            let result = Task { try await withDependencies(from: model) { try await body() } }
            try await Task.sleep(for: .milliseconds(50))
            gate.open()
            await #expect(throws: CancellationError.self) { try await abandoned.value }
            return try await result.value
        }

        // someone else who wants the project doesn't get the cancelled reload's result
        var updates = await model.updates().makeAsyncIterator()
        #expect(try await withCancelledReload { try await model.snapshot().generation } == 1)
        guard case .loaded = await updates.next() else {
            Issue.record("Expected a loaded update")
            return
        }

        // nor does the build server, which doesn't retry failures
        try Data("struct Added {}\n".utf8).write(to: root.appending(path: "Sources/App/Added.swift"))
        _ = try await withCancelledReload {}
        #expect(await withDependencies(from: model) { await model.refresh() })
        #expect(await model.lastSnapshot?.generation == 2)
    }

    #if os(macOS)
    @Test(.requiresXcode, .timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func updatesWaitForLeases() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let root = try makePackage(in: temporary.url)
        let model = ProjectModel(directory: root)
        defer { Task { await model.close() } }
        let parameters = ConfiguredBuild.Parameters()
        let build = try await model.makeConfiguredBuild(for: parameters)
        defer { Task { await build.close() } }

        try Data("struct Added {}\n".utf8).write(to: root.appending(path: "Sources/App/Added.swift"))
        let newer = try await model.snapshot()
        #expect(newer.generation == 2)
        let update = try await build.withScope(.test()) { scoped in
            // withScope already brought the configured build up to date
            #expect(scoped.snapshot.generation == 2)
            try Data("struct Again {}\n".utf8).write(to: root.appending(path: "Sources/App/Again.swift"))
            let newest = try await model.snapshot()
            let update = Task { try await build.update(to: newest) }
            for _ in 0..<10 { await Task.yield() }
            #expect(await build.snapshot.generation == 2)
            return update
        }
        try await update.value
        #expect(await build.snapshot.generation == 3)
    }

    @Test(.requiresXcode, .timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func cancellationOnlyStopsUnneededConfiguration() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let model = ProjectModel(directory: try makePackage(in: temporary.url))
        defer { await model.close() }
        // configuration can't finish until this is open
        let gate = ToolchainGate()
        func configure() async -> Task<ConfiguredBuild, any Error> {
            let task = Task {
                try await withDependencies {
                    $0.toolchainProvider = gate.provider
                } operation: {
                    try await model.configuredBuild(for: ConfiguredBuild.Parameters())
                }
            }
            for _ in 0..<10 { await Task.yield() }
            return task
        }

        gate.close()
        let only = await configure()
        await gate.waitUntilReached()
        only.cancel()
        await gate.waitUntilCancelled()
        gate.open()
        await #expect(throws: CancellationError.self) { try await only.value }

        let first = await configure()
        let second = await configure()
        first.cancel()
        let build = try await second.value
        #expect(try await configure().value === build)
    }

    @Test(.requiresXcode, .timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func operationsWaitForUpdates() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectModel")
        let root = try makePackage(in: temporary.url)
        let model = ProjectModel(directory: root)
        defer { Task { await model.close() } }
        let build = try await model.makeConfiguredBuild(for: ConfiguredBuild.Parameters())
        defer { Task { await build.close() } }

        let tasks = try await build.withScope(.test()) { _ in
            try Data("struct Added {}\n".utf8).write(to: root.appending(path: "Sources/App/Added.swift"))
            // the first of these starts an update, which the rest wait for
            let tasks = (0..<8).map { _ in
                Task { try await build.withScope(.test()) { $0.snapshot.generation } }
            }
            try await Task.sleep(for: .milliseconds(500))
            return tasks
        }
        for task in tasks { #expect(try await task.value == 2) }
    }
    #endif

    private func makePackage(in directory: URL) throws -> URL {
        let root = directory.appending(path: "App").resolvingSymlinksInPath()
        let sources = root.appending(path: "Sources/App")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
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
        return root
    }
}

/// Holds up anything that needs the toolchain, e.g. loading a package.
private final class ToolchainGate: Sendable {
    private struct State {
        var isClosed = false
        var isReached = false
        var isCancelled = false
    }

    private let state = LockIsolated(State())

    var provider: ToolchainProvider {
        ToolchainProvider {
            if self.state.isClosed {
                self.state.withValue { $0.isReached = true }
                while self.state.isClosed {
                    // keep going until we're opened, even if we're cancelled
                    if Task.isCancelled { self.state.withValue { $0.isCancelled = true } }
                    await Self.pause()
                }
                try Task.checkCancellation()
            }
            return try await ToolchainProvider.liveValue.toolchain()
        }
    }

    func close() { state.setValue(State(isClosed: true)) }
    func open() { state.withValue { $0.isClosed = false } }

    func waitUntilReached() async {
        while !state.isReached { await Self.pause() }
    }

    func waitUntilCancelled() async {
        while !state.isCancelled { await Self.pause() }
    }

    private static func pause() async {
        // unlike Task.sleep, this waits even if we're cancelled
        await Task { try? await Task.sleep(for: .milliseconds(1)) }.value
    }
}
