import BuildServerProtocol
import CustomDump
import Dependencies
import Foundation
import LanguageServerProtocol
import LanguageServerProtocolTransport
import Testing
import XUtils
@testable import XToolSupport

#if os(macOS)
struct BuildServerReloadTests {
    @Test(.requiresXcode, .timeLimit(.minutes(3)))
    func reloadsProjectWhenFilesChange() async throws {
        let temporary = try TemporaryDirectory(name: "BSP Reload")
        let root = temporary.url.appending(path: "App").resolvingSymlinksInPath()
        try writeManifest(targets: ["First"], at: root)
        try write("public struct First {}\n", to: root.appending(path: "Sources/First/First.swift"))
        try Data("version: 1\norgID: org.example\nskipLSP: true\n".utf8).write(to: root.appending(path: "xtool.yml"))

        try await withDependencies {
            $0.out = .liveValue
            $0.shutdownRegistry = .liveValue
        } operation: {
            let reloads = ReloadRecorder()
            let client = LocalConnection(receiverName: "test client", handler: reloads)
            defer { client.close() }
            let server = XToolBuildServer(triple: "arm64-apple-ios", connectionToClient: client, exitHandler: { _ in })
            defer { await server.close() }
            let connection = LocalConnection(receiverName: "test server", handler: server)
            defer { connection.close() }

            let response = try await connection.send(InitializeBuildRequest(
                displayName: "Test", version: "1.0", bspVersion: "2.2.0", rootUri: URI(root),
                capabilities: BuildClientCapabilities(languageIds: [.swift])
            ))
            let watchers = SourceKitInitializeBuildResponseData(fromLSPAny: response.data)?.watchers ?? []
            #expect(watchers.contains { $0.globPattern == "**/Package.swift" })
            await server.handle(notification: OnBuildInitializedNotification())
            _ = try await connection.send(WorkspaceWaitForBuildSystemUpdatesRequest())
            #expect(try await targetNames(connection) == ["First"])

            func changed(_ events: [FileEvent]) async throws {
                await server.handle(notification: OnWatchedFilesDidChangeNotification(changes: events))
                _ = try await connection.send(WorkspaceWaitForBuildSystemUpdatesRequest())
            }

            // a new source file in an existing target
            let added = root.appending(path: "Sources/First/Added.swift")
            try write("struct Added {}\n", to: added)
            try await changed([FileEvent(uri: DocumentURI(added), type: .created)])
            #expect(try await sources(connection, target: "First").contains(DocumentURI(added)))

            // a new target
            try writeManifest(targets: ["First", "Second"], at: root)
            try write("public struct Second {}\n", to: root.appending(path: "Sources/Second/Second.swift"))
            try await changed([
                FileEvent(uri: DocumentURI(root.appending(path: "Package.swift")), type: .changed),
                FileEvent(uri: DocumentURI(root.appending(path: "Sources/Second/Second.swift")), type: .created),
            ])
            #expect(try await targetNames(connection) == ["First", "Second"])

            // irrelevant files don't affect the project
            let readme = root.appending(path: "README.md")
            try write("# App\n", to: readme)
            try await changed([FileEvent(uri: DocumentURI(readme), type: .created)])
            #expect(try await targetNames(connection) == ["First", "Second"])

            // a broken manifest keeps the last good project
            try write("this is not swift", to: root.appending(path: "Package.swift"))
            #expect(reloads.statuses.value == [.ok, .ok])
            try await changed([FileEvent(uri: DocumentURI(root.appending(path: "Package.swift")), type: .changed)])
            #expect(try await targetNames(connection) == ["First", "Second"])
            #expect(reloads.statuses.value == [.ok, .ok, .error])

            _ = try await connection.send(BuildShutdownRequest())
        }
    }

    private func targetNames(_ connection: LocalConnection) async throws -> [String] {
        try await connection.send(WorkspaceBuildTargetsRequest()).targets
            .compactMap(\.displayName)
            .filter { ["First", "Second"].contains($0) }
            .sorted()
    }

    private func sources(_ connection: LocalConnection, target name: String) async throws -> [DocumentURI] {
        let targets = try await connection.send(WorkspaceBuildTargetsRequest()).targets
        let target = try #require(targets.first { $0.displayName == name })
        return try await connection.send(BuildTargetSourcesRequest(targets: [target.id])).items
            .flatMap(\.sources).map(\.uri)
    }

    private func writeManifest(targets: [String], at root: URL) throws {
        let list = targets.map { "\"\($0)\"" }.joined(separator: ", ")
        try write("""
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(
            name: "App",
            platforms: [.iOS(.v17)],
            products: [.library(name: "App", targets: [\(list)])],
            targets: [\(targets.map { ".target(name: \"\($0)\")" }.joined(separator: ", "))]
        )
        """, to: root.appending(path: "Package.swift"))
    }

    private func write(_ contents: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }
}

/// Records how each reload that the build server reports finished.
private final class ReloadRecorder: MessageHandler {
    let statuses = LockIsolated<[StatusCode]>([])

    func handle(_ notification: some NotificationType) {
        guard let finished = notification as? TaskFinishNotification else { return }
        statuses.withValue { $0.append(finished.status) }
    }

    func handle<Request: RequestType>(
        _ request: Request, id: RequestID, reply: @escaping @Sendable (LSPResult<Request.Response>) -> Void
    ) {
        reply(.failure(.methodNotFound(Request.method)))
    }
}
#endif
