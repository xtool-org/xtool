import XCLIUtils
import ArgumentParser
import BuildServerProtocol
import Foundation
import LanguageServerProtocol
import XUtils
import Projserver
import Dependencies

struct DevBSPCommand: ProjserverCommand {
    static let configuration = CommandConfiguration(
        commandName: "build-server",
        abstract: "Run build server",
    )

    @Option
    var triple: String?

    @Option(help: "Xcode scheme to build (overrides xtool.yml)")
    var scheme: String?

    @OptionGroup var projserverOptions: ProjserverOptions

    func run() async throws {
        let transport = BSPCommandTransport()
        // Only BSP frames may be written to the client's stdout.
        try await withDependencies {
            let output = $0.out
            $0.out = CommandOutput { data, _, flush in output.write(data, .stderr, flush) }
        } operation: {
            let server = XToolBuildServer(
                triple: triple ?? PackOperation.defaultTriple,
                scheme: scheme,
                connectionToClient: transport.connection,
                exitHandler: { _ in transport.connection.close() }
            )
            defer { await server.close() }
            try await transport.run(receiveHandler: server)
        }
    }
}

// MARK: Finding the project

extension DevBSPCommand {
    /// Runs the build server on the server of the project that the BSP client asks for.
    ///
    /// The working directory isn't necessarily that project: SourceKit-LSP launches build servers in its own
    /// working directory, so if an editor opens a directory with several projects in it, they all have the
    /// same one. Instead, the project is the `rootUri` in the first message that the client sends.
    func withDispatchDependencies(_ operation: () async throws -> Void) async throws {
        let (project, input) = try await Self.findProject(input: d.input)
        try await withDependencies {
            $0.input = input
            if let project { $0.workingDirectory = project }
        } operation: {
            try await operation()
        }
    }

    /// Reads the first message from `input`, to find the project that the client asks for.
    ///
    /// Returns an input that still has that message. If the message doesn't name a project then `project` is
    /// `nil`, and it's up to the build server to respond to it.
    static func findProject(input: CommandInput) async throws -> (project: URL?, input: CommandInput) {
        var received = Data()
        while let chunk = try await input.read() {
            received.append(chunk)
            switch FirstMessage(in: received) {
            case .incomplete: continue
            case .invalid: return (nil, input.prepending(received))
            case .complete(let content): return (project(in: content), input.prepending(received))
            }
        }
        return (nil, input.prepending(received))
    }

    private static func project(in message: Data) -> URL? {
        struct Message: Decodable {
            struct Params: Decodable {
                var rootUri: URI
            }
            var method: String
            var params: Params
        }
        guard let message = try? JSONDecoder().decode(Message.self, from: message),
              message.method == InitializeBuildRequest.method,
              let directory = message.params.rootUri.fileURL,
              directory.dirExists else { return nil }
        return directory
    }

    private enum FirstMessage {
        case incomplete
        case invalid
        case complete(Data)

        /// Far longer than any real header.
        private static let maxHeaderLength = 4096

        init(in data: Data) {
            guard let separator = data.firstRange(of: Data("\r\n\r\n".utf8)) else {
                self = data.count > Self.maxHeaderLength ? .invalid : .incomplete
                return
            }
            let header = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
            let field = #/^content-length:\s*(\d+)\s*$/#.ignoresCase().anchorsMatchLineEndings()
            guard let match = header.firstMatch(of: field), let length = Int(match.1) else {
                self = .invalid
                return
            }
            let content = data[separator.upperBound...]
            self = content.count < length ? .incomplete : .complete(Data(content.prefix(length)))
        }
    }
}
