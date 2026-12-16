import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
import XCLIUtils
import XUtils
@testable import XToolSupport

@Suite(.timeLimit(.minutes(1)))
struct DevBSPCommandTests {
    @Test
    func dispatchesToTheProjectThatTheClientAsksFor() async throws {
        let temporary = try TemporaryDirectory(name: "BSP Dispatch")
        let project = temporary.url.appending(path: "Nested Projéct", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let messages = initialize(rootURI: project.absoluteString)
            + frame(#"{"jsonrpc":"2.0","method":"build/initialized","params":{}}"#)

        for isFragmented in [false, true] {
            let (directory, input) = try await dispatch(isFragmented ? messages.map { Data([$0]) } : [messages])
            #expect(directory.resolvingSymlinksInPath().path == project.resolvingSymlinksInPath().path)
            // the build server still has to see everything that the client sent
            #expect(input == messages)
        }
    }

    @Test
    func doesNotWaitForMoreThanTheFirstMessage() async throws {
        let temporary = try TemporaryDirectory(name: "BSP Dispatch")
        let channel = DataChannel()
        defer { channel.finish(error: nil) }
        channel.write(initialize(rootURI: temporary.url.absoluteString))
        // the client won't send anything else until it gets a response, so the channel stays open
        let (project, _) = try await DevBSPCommand.findProject(input: CommandInput(channel: channel))
        #expect(project?.resolvingSymlinksInPath().path == temporary.url.resolvingSymlinksInPath().path)
    }

    @Test
    func acceptsOtherHeaders() async throws {
        let temporary = try TemporaryDirectory(name: "BSP Dispatch")
        let type = Data("Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n".utf8)
        let (directory, _) = try await dispatch([type + initialize(rootURI: temporary.url.absoluteString)])
        #expect(directory.resolvingSymlinksInPath().path == temporary.url.resolvingSymlinksInPath().path)
    }

    @Test(arguments: [
        initialize(rootURI: "https://example.com/project"),
        initialize(rootURI: "file:///nonexistent/project"),
        frame(#"{"jsonrpc":"2.0","id":1,"method":"build/initialize"}"#),
        frame(#"{"jsonrpc":"2.0","id":1,"method":"workspace/buildTargets","params":{"rootUri":"file:///"}}"#),
        frame("not json"),
        Data("Content-Length: many\r\n\r\n{}".utf8),
        Data("Content-Length: -1\r\n\r\n{}".utf8),
        Data("Content-Length: 100\r\n\r\ntruncated".utf8),
        Data(repeating: UInt8(ascii: "x"), count: 10_000),
        Data(),
    ])
    func fallsBackToTheWorkingDirectory(message: Data) async throws {
        let (directory, input) = try await dispatch([message])
        #expect(directory.path == "/working/directory")
        #expect(input == message)
    }

    /// The working directory and input that the command is dispatched with, if the client sends `chunks`.
    private func dispatch(_ chunks: [Data]) async throws -> (directory: URL, input: Data) {
        let remaining = LockIsolated(chunks)
        let command = try DevBSPCommand.parse([])
        return try await withDependencies {
            $0.workingDirectory = URL(filePath: "/working/directory", directoryHint: .isDirectory)
            $0.input = CommandInput(read: { _ in remaining.withValue { $0.isEmpty ? nil : $0.removeFirst() } })
        } operation: {
            var result: (URL, Data)?
            try await command.withDispatchDependencies {
                var input = Data()
                while let chunk = try await d.input.read() { input += chunk }
                result = (d.workingDirectory, input)
            }
            return try #require(result)
        }
    }
}

private func initialize(rootURI: String) -> Data {
    frame("""
    {"jsonrpc":"2.0","id":1,"method":"build/initialize","params":{"displayName":"Test","version":"1.0",\
    "bspVersion":"2.2.0","rootUri":"\(rootURI)","capabilities":{"languageIds":["swift"]}}}
    """)
}

private func frame(_ json: String) -> Data {
    Data("Content-Length: \(json.utf8.count)\r\n\r\n\(json)".utf8)
}
