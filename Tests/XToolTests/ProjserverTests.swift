@testable import XCLIUtils
@testable import Projserver
import ArgumentParser
import Dependencies
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import Testing
import XUtils
@testable import XToolSupport

struct ProjserverTests {
    @Test(.timeLimit(.minutes(1)))
    func commandsUseConfiguredErrorFormatting() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner = ProjserverCommandRunner(
                version: .unversioned,
                run: { _ in throw Console.Error("original") },
                describeError: { _ in (7, "formatted") }
            )
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        try await connection.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        var packets = connection.packets.makeAsyncIterator()
        #expect(try await packets.next() == .output(id: 1, data: Data("formatted\n".utf8), stream: .stderr))
        #expect(try await packets.next() == .finished(id: 1, result: .exited(code: 7)))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func commandsPrintErrorDetailsIfTheirClientAsks(isDebugging: Bool) async throws {
        let temporary = try TemporaryDirectory(name: "Projserver Errors")
        try Data("version: 1\nproject: Missing.xcodeproj\n".utf8).write(to: temporary.url.appending(path: "xtool.yml"))
        let commands = withDependencies {
            $0.projserverCommandRunner = .liveValue
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        try await connection.send(.run(
            id: 1, arguments: ["dev", "build"], workingDirectory: temporary.url.path,
            environment: isDebugging ? ["XTL_DEBUG_ERRORS": "1"] : [:]
        )).get()

        var output = ""
        var packets = connection.packets.makeAsyncIterator()
        while let packet = try await packets.next() {
            if case .output(_, let data, _) = packet { output += String(decoding: data, as: UTF8.self) }
            guard case .finished(_, let result) = packet else { continue }
            #expect(result == .exited(code: 1))
            break
        }
        #expect(output.contains("Error: xtool.yml: Could not find project"))
        #expect(output.contains("ERROR DETAILS:") == isDebugging)
    }

    @Test
    func promptsPreserveLinesAndReportEOF() async throws {
        let input = DataChannel()
        input.write(Data("first\n\né".utf8))
        input.write(Data("clair\nlast".utf8))
        input.finish(error: nil)
        let (printed, output) = AsyncStream.makeStream(of: String.self)
        try await withDependencies {
            $0.input = CommandInput(channel: input)
            $0.out.write = { data, _, _ in output.yield(String(decoding: data, as: UTF8.self)) }
        } operation: {
            for expected in ["first", "", "éclair", "last"] {
                #expect(try await Console.prompt("Choose: ") == expected)
            }
            do {
                _ = try await Console.confirm("Continue?")
                Issue.record("Expected EOF to terminate the prompt")
            } catch let error as Console.Error {
                #expect(error.description.contains("Input ended"))
            }
        }
        output.finish()
        var messages: [String] = []
        for await message in printed { messages.append(message) }
        #expect(messages == Array(repeating: "Choose: ", count: 4) + ["Continue? (yes/no): "])
    }

    @Test(.timeLimit(.minutes(1)))
    func commandsShareProjectStoreAcrossConnections() async throws {
        let store = ProjectStore()
        let commands = withDependencies {
            $0.projectStore = store
            $0.projserverCommandRunner.run = { _ in
                @Dependency(\.projectStore) var projectStore
                #expect(projectStore === store)
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        do {
            for _ in 0..<2 {
                let connection = try await server.connect()
                let id = 1
                try await connection.send(.run(id: id, arguments: [], workingDirectory: "/")).get()
                var packets = connection.packets.makeAsyncIterator()
                #expect(try await packets.next() == .finished(id: id, result: .exited(code: 0)))
                connection.close()
            }
        } catch {
            await server.close()
            throw error
        }
        await server.close()
        await store.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func commandsRunInTheirClientsWorkingDirectories() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                @Dependency(\.workingDirectory) var workingDirectory
                d.out.print(workingDirectory.path, terminator: "")
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        var packets = connection.packets.makeAsyncIterator()
        for (id, directory) in zip(1..., ["/first/project", "/second/project"]) {
            try await connection.send(.run(id: id, arguments: [], workingDirectory: directory)).get()
            #expect(try await packets.next() == .output(id: id, data: Data(directory.utf8), stream: .stdout))
            #expect(try await packets.next() == .finished(id: id, result: .exited(code: 0)))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func commandsSeeTheirClientsEnvironments() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                @Dependency(\.rawCommandEnvironment) var environment
                d.out.print(environment["CLIENT"] ?? "unset", terminator: "")
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        var packets = connection.packets.makeAsyncIterator()
        for (id, environment) in zip(1..., [["CLIENT": "first"], ["CLIENT": "second"], [:]]) {
            try await connection.send(.run(id: id, arguments: [], workingDirectory: "/", environment: environment)).get()
            let expected = environment["CLIENT"] ?? "unset"
            #expect(try await packets.next() == .output(id: id, data: Data(expected.utf8), stream: .stdout))
            #expect(try await packets.next() == .finished(id: id, result: .exited(code: 0)))
        }
    }

    @Test
    func projserverInline() async throws {
        try await withDependencies {
            $0.rawProcessEnvironment = ProcessEnvironment(variables: ["SHELL_ONLY": "1"])
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_ENV_FOO": "bar", "SHELL_ONLY": "1"])
            $0.projserverCommandRunner.run = { arguments in
                #expect(arguments == ["inline"])
                // the same environment that it'd have on a server
                #expect(d.rawProcessEnvironment.variables() == ["FOO": "bar", "PATH": BuildEnvironment.defaultPath])
            }
        } operation: {
            let command = try InlineProjserverCommand.parse(["--projserver-inline"])
            try await command.dispatch(arguments: ["unused remote arguments"])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func numericIDsIncreasePerConnection() async throws {
        let server = try await TestProjserver.start(commands: Projserver(identity: ProjserverIdentity(baseVersion: "test")))
        defer { await server.close() }
        let connection = try await server.connect()
        let other = try await server.connect()
        defer { connection.close(); other.close() }
        let ids = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            for _ in 0..<100 {
                group.addTask { connection.nextCommandID() }
            }
            var ids: [Int] = []
            for await id in group { ids.append(id) }
            return ids.sorted()
        }
        #expect(ids == Array(1...100))
        let copy = connection
        #expect(copy.nextCommandID() == 101)
        #expect(other.nextCommandID() == 1)
    }

    @Test
    func fragmentedAndCoalescedPackets() throws {
        let id = 1
        let requests: [ProjserverRequestPacket] = [
            .authenticate(token: "client-token"),
            .shutdown,
            .run(id: id, arguments: ["dev", "path with spaces", "é", ""], workingDirectory: "/"),
            .cancel(id: id),
            .input(id: id, data: Data([0, 255, 128, 10])),
            .input(id: id, data: nil),
        ]
        let responses: [ProjserverResponsePacket] = [
            .hello(identity: ProjserverIdentity(baseVersion: "test"), isDraining: false, token: "server-token"),
            .authenticated,
            .output(id: id, data: Data(String(repeating: "output\n", count: 20_000).utf8), stream: .stdout),
            .finished(id: id, result: .exited(code: 42)),
        ]
        try checkPacketRoundTrip(requests)
        try checkPacketRoundTrip(responses)
    }

    private func checkPacketRoundTrip<Packet: Codable & Sendable & Equatable>(_ packets: [Packet]) throws {
        var buffer = ByteBuffer()
        for packet in packets { try ProjserverPacketEncoder<Packet>().encode(data: packet, out: &buffer) }
        let channel = EmbeddedChannel(handler: ByteToMessageHandler(ProjserverPacketDecoder<Packet>()))
        defer { _ = try? channel.finish() }
        // Split both the length prefix and JSON body; the remaining packets arrive together.
        for count in [1, 2, 7, buffer.readableBytes - 10] {
            let slice = buffer.readSlice(length: count)
            try channel.writeInbound(try #require(slice))
        }
        for packet in packets {
            #expect(try channel.readInbound(as: Packet.self) == packet)
        }
        #expect(try channel.readInbound(as: Packet.self) == nil)
    }

    @Test(arguments: [UInt32(0), UInt32(16 * 1024 * 1024 + 1)])
    func rejectsInvalidPacketLengths(length: UInt32) throws {
        let channel = EmbeddedChannel(handler: ByteToMessageHandler(ProjserverPacketDecoder<ProjserverRequestPacket>()))
        defer { _ = try? channel.finish() }
        var buffer = ByteBuffer()
        buffer.writeInteger(length)
        #expect(throws: (any Error).self) { try channel.writeInbound(buffer) }
    }

    @Test
    func rejectsPacketsInTheWrongDirection() throws {
        let id = 1
        let server = EmbeddedChannel(handler: ByteToMessageHandler(ProjserverPacketDecoder<ProjserverRequestPacket>()))
        let client = EmbeddedChannel(handler: ByteToMessageHandler(ProjserverPacketDecoder<ProjserverResponsePacket>()))
        defer { _ = try? server.finish(); _ = try? client.finish() }
        var request = ByteBuffer()
        var response = ByteBuffer()
        try ProjserverPacketEncoder<ProjserverRequestPacket>().encode(data: .cancel(id: id), out: &request)
        try ProjserverPacketEncoder<ProjserverResponsePacket>().encode(data: .finished(id: id, result: .cancelled), out: &response)
        #expect(throws: (any Error).self) { try server.writeInbound(response) }
        #expect(throws: (any Error).self) { try client.writeInbound(request) }
    }

    @Test
    func rejectsMalformedAndTruncatedPackets() throws {
        let malformed = EmbeddedChannel(handler: ByteToMessageHandler(ProjserverPacketDecoder<ProjserverRequestPacket>()))
        defer { _ = try? malformed.finish() }
        var buffer = ByteBuffer()
        buffer.writeInteger(UInt32(1))
        buffer.writeString("{")
        #expect(throws: (any Error).self) { try malformed.writeInbound(buffer) }

        let truncated = EmbeddedChannel(handler: ByteToMessageHandler(ProjserverPacketDecoder<ProjserverRequestPacket>()))
        var partial = ByteBuffer()
        partial.writeInteger(UInt32(100))
        partial.writeString("{")
        try truncated.writeInbound(partial)
        #expect(throws: (any Error).self) { try truncated.finish() }
    }

    @Test(.timeLimit(.minutes(1)))
    func rawArgumentsOutputErrorsAndReconnects() async throws {
        let arguments = ["command", "path with spaces", "--flag=value", "é", ""]
        let text = String(repeating: "large output\n", count: 20_000)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { received in
                if received == ["fail"] { throw Console.Error("Command failed") }
                #expect(received == arguments)
                @Dependency(\.out) var output
                output.write(Data(text.utf8), .stdout, false)
                output.write(Data("warning\n".utf8), .stderr, false)
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        do {
            for _ in 0..<2 {
                let connection = try await server.connect()
                var packets = connection.packets.makeAsyncIterator()
                let id = 1
                try await connection.send(.run(id: id, arguments: arguments, workingDirectory: "/")).get()
                #expect(try await packets.next() == .output(id: id, data: Data(text.utf8), stream: .stdout))
                #expect(try await packets.next() == .output(id: id, data: Data("warning\n".utf8), stream: .stderr))
                #expect(try await packets.next() == .finished(id: id, result: .exited(code: 0)))

                let failedID = 2
                try await connection.send(.run(id: failedID, arguments: ["fail"], workingDirectory: "/")).get()
                let expected = XToolCommand.fullMessage(for: Console.Error("Command failed")) + "\n"
                #expect(try await packets.next() == .output(id: failedID, data: Data(expected.utf8), stream: .stderr))
                #expect(try await packets.next() == .finished(id: failedID, result: .exited(code: 1)))
                connection.close()
                try await connection.channel.closeFuture.get()
            }
        } catch {
            await server.close()
            throw error
        }
        await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationIsScopedToItsConnection() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { arguments in
                @Dependency(\.out) var output
                output.write(Data("started".utf8), .stdout, false)
                if arguments == ["slow"] { try await Task.sleep(for: .seconds(30)) }
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        do {
            let first = try await server.connect()
            let second = try await server.connect()
            var firstPackets = first.packets.makeAsyncIterator()
            var secondPackets = second.packets.makeAsyncIterator()
            let id = 1
            try await first.send(.run(id: id, arguments: ["slow"], workingDirectory: "/")).get()
            #expect(try await firstPackets.next() == .output(id: id, data: Data("started".utf8), stream: .stdout))
            try await second.send(.cancel(id: id)).get()
            // A command on the second connection proves its cancel has been processed.
            let otherID = 1
            try await second.send(.run(id: otherID, arguments: [], workingDirectory: "/")).get()
            #expect(try await secondPackets.next() == .output(id: otherID, data: Data("started".utf8), stream: .stdout))
            #expect(try await secondPackets.next() == .finished(id: otherID, result: .exited(code: 0)))
            try await first.send(.cancel(id: id)).get()
            #expect(try await firstPackets.next() == .finished(id: id, result: .cancelled))
            first.close()
            second.close()
        } catch {
            await server.close()
            throw error
        }
        await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func clientForwardsOutputExitCodesAndCancellation() async throws {
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (received, output) = AsyncStream.makeStream(of: String.self)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { arguments in
                @Dependency(\.out) var output
                output.write(Data("hello".utf8), .stdout, false)
                if arguments == ["slow"] {
                    start.yield(())
                    try await Task.sleep(for: .seconds(30))
                }
                if arguments == ["fail"] { throw ExitCode(42) }
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        do {
            try await withDependencies {
                $0.out.write = { data, _, _ in output.yield(String(decoding: data, as: UTF8.self)) }
                $0.input = CommandInput(read: { _ in nil })
            } operation: {
                let client = ProjserverClient(options: ProjserverServerOptions())
                let connection = try await server.connect()
                defer { connection.close() }
                try await client.invokeCommand(arguments: [], connection: connection)
                var received = received.makeAsyncIterator()
                #expect(await received.next() == "hello")
                do {
                    try await client.invokeCommand(arguments: ["fail"], connection: connection)
                    Issue.record("Expected the remote exit code")
                } catch let error as ExitCode {
                    #expect(error.rawValue == 42)
                }
                let task = Task { try await client.invokeCommand(arguments: ["slow"], connection: connection) }
                var started = started.makeAsyncIterator()
                _ = await started.next()
                task.cancel()
                do {
                    try await task.value
                    Issue.record("Expected cancellation")
                } catch is CancellationError {}
            }
        } catch {
            await server.close()
            throw error
        }
        await server.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func disconnectCancelsCommandsAndReportsUnfinishedInvocation() async throws {
        let (cancelled, cancellation) = AsyncStream.makeStream(of: Void.self)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                @Dependency(\.out) var output
                output.write(Data("started".utf8), .stdout, false)
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancellation.yield(())
                    throw error
                }
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        do {
            let connection = try await server.connect()
            var packets = connection.packets.makeAsyncIterator()
            let id = 1
            try await connection.send(.run(id: id, arguments: [], workingDirectory: "/")).get()
            #expect(try await packets.next() == .output(id: id, data: Data("started".utf8), stream: .stdout))
            connection.close()
            var cancelled = cancelled.makeAsyncIterator()
            #expect(await cancelled.next() != nil)

            let second = try await server.connect()
            let invocation = Task {
                try await withDependencies {
                    $0.out.write = { _, _, _ in second.close() }
                    $0.input = CommandInput(read: { _ in nil })
                } operation: {
                    try await ProjserverClient(options: ProjserverServerOptions())
                        .invokeCommand(arguments: [], connection: second)
                }
            }
            do {
                try await invocation.value
                Issue.record("Expected a disconnect error")
            } catch let error as Console.Error {
                #expect(error.description.contains("disconnected"))
            }
        } catch {
            await server.close()
            throw error
        }
        await server.close()
    }

}

extension ProjserverTests {
    @Test(.timeLimit(.minutes(1)))
    func clientForwardsInputAndRemotePrompts() async throws {
        let input = DataChannel()
        input.write(Data("hello\nwor".utf8))
        input.write(Data("ld\nfinal".utf8))
        input.finish(error: nil)
        let (printed, output) = AsyncStream.makeStream(of: String.self)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ async throws in
                for expected in ["hello", "world", "final"] {
                    #expect(try await Console.prompt("Enter: ") == expected)
                }
                @Dependency(\.input) var input
                #expect(try await input.readLine() == nil)
                d.out.print("done")
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        try await withDependencies {
            $0.input = CommandInput(channel: input)
            $0.out.write = { data, _, _ in output.yield(String(decoding: data, as: UTF8.self)) }
        } operation: {
            try await ProjserverClient(options: ProjserverServerOptions())
                .invokeCommand(arguments: [], connection: connection)
        }
        output.finish()
        var messages: [String] = []
        for await message in printed { messages.append(message) }
        #expect(messages == ["Enter: ", "Enter: ", "Enter: ", "done\n"])
    }

    @Test(.timeLimit(.minutes(1)))
    func inputIsScopedToCommandAndConnection() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { arguments in
                @Dependency(\.input) var input
                @Dependency(\.out) var output
                let data = try await input.read()
                #expect(data == Data(arguments[0].utf8))
                #expect(try await input.read() == nil)
                output.write(Data(arguments[0].utf8), .stdout, false)
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let first = try await server.connect()
        let second = try await server.connect()
        defer { first.close(); second.close() }
        var packets = first.packets.makeAsyncIterator()
        let firstID = 1
        let otherID = 2
        try await first.send(.run(id: firstID, arguments: ["first"], workingDirectory: "/")).get()
        try await first.send(.run(id: otherID, arguments: ["other"], workingDirectory: "/")).get()
        // Wrong owners cannot supply bytes or prematurely close a command's input.
        try await second.send(.input(id: firstID, data: Data("wrong".utf8))).get()
        try await second.send(.input(id: firstID, data: nil)).get()
        let barrier = 1
        try await second.send(.run(id: barrier, arguments: ["barrier"], workingDirectory: "/")).get()
        try await second.send(.input(id: barrier, data: Data("barrier".utf8))).get()
        try await second.send(.input(id: barrier, data: nil)).get()
        var secondPackets = second.packets.makeAsyncIterator()
        #expect(try await secondPackets.nextResponse() == .output(id: barrier, data: Data("barrier".utf8), stream: .stdout))
        #expect(try await secondPackets.nextResponse() == .finished(id: barrier, result: .exited(code: 0)))
        try await first.send(.input(id: otherID, data: Data("other".utf8))).get()
        try await first.send(.input(id: otherID, data: nil)).get()
        #expect(try await packets.nextResponse() == .output(id: otherID, data: Data("other".utf8), stream: .stdout))
        #expect(try await packets.nextResponse() == .finished(id: otherID, result: .exited(code: 0)))
        // Late input is ignored and cannot affect the still-running first command.
        try await first.send(.input(id: otherID, data: Data("late".utf8))).get()
        try await first.send(.input(id: firstID, data: Data("first".utf8))).get()
        try await first.send(.input(id: firstID, data: nil)).get()
        #expect(try await packets.nextResponse() == .output(id: firstID, data: Data("first".utf8), stream: .stdout))
        #expect(try await packets.nextResponse() == .finished(id: firstID, result: .exited(code: 0)))
    }

    @Test(.timeLimit(.minutes(1)))
    func clientOnlyReadsRequestedInput() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in d.out.print("done") }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        try await withDependencies {
            $0.input = CommandInput(read: { _ in
                Issue.record("The command didn't read any input")
                return nil
            })
            $0.out.write = { _, _, _ in }
        } operation: {
            try await ProjserverClient(options: ProjserverServerOptions())
                .invokeCommand(arguments: [], connection: connection)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func inputIsRequestedOneChunkAtATime() async throws {
        let (requested, confirmRequest) = AsyncStream.makeStream(of: Void.self)
        defer { confirmRequest.finish() }
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                // Giving up on a read doesn't withdraw its request, so the next read shares it.
                let abandoned = Task { [input = d.input] in try await input.read() }
                for await _ in requested { break }
                abandoned.cancel()
                _ = await abandoned.result
                d.out.print("abandoned", terminator: "")
                for _ in 0..<3 {
                    let data = try await d.input.read(upTo: .bytes(2))
                    d.out.print(String(decoding: data ?? Data(), as: UTF8.self), terminator: "")
                }
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        var packets = connection.packets.makeAsyncIterator()
        func output(_ text: String) -> ProjserverResponsePacket { .output(id: 1, data: Data(text.utf8), stream: .stdout) }
        try await connection.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        #expect(try await packets.next() == .inputRequest(id: 1))
        confirmRequest.yield(())
        #expect(try await packets.next() == output("abandoned"))
        try await connection.send(.input(id: 1, data: Data("aabb".utf8))).get()
        #expect(try await packets.next() == output("aa"))
        #expect(try await packets.next() == output("bb"))
        // only now is there nothing left to read
        #expect(try await packets.next() == .inputRequest(id: 1))
        try await connection.send(.input(id: 1, data: Data("cc".utf8))).get()
        #expect(try await packets.next() == output("cc"))
        #expect(try await packets.next() == .finished(id: 1, result: .exited(code: 0)))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationAndDisconnectUnblockRemoteInput() async throws {
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                defer { end.yield(()) }
                _ = try await Console.prompt("Waiting: ")
                Issue.record("Expected input read to be cancelled")
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        var endedIterator = ended.makeAsyncIterator()
        for disconnect in [false, true] {
            let connection = try await server.connect()
            var packets = connection.packets.makeAsyncIterator()
            let id = 1
            try await connection.send(.run(id: id, arguments: [], workingDirectory: "/")).get()
            #expect(try await packets.next() == .output(id: id, data: Data("Waiting: ".utf8), stream: .stdout))
            #expect(try await packets.next() == .inputRequest(id: id))
            if disconnect {
                connection.close()
            } else {
                try await connection.send(.cancel(id: id)).get()
                #expect(try await packets.next() == .finished(id: id, result: .cancelled))
                connection.close()
            }
            #expect(await endedIterator.next() != nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func completionAndCancellationStopClientInput() async throws {
        for cancel in [false, true] {
            let (waiting, wait) = AsyncStream.makeStream(of: Void.self)
            let (stopped, stop) = AsyncStream.makeStream(of: Void.self)
            let commands = withDependencies {
                $0.projserverCommandRunner.run = { _ in
                    if cancel {
                        _ = try await Console.prompt("Waiting: ")
                    } else {
                        // Finish while the client is still reading the input that this requests.
                        let read = Task { [input = d.input] in try await input.read() }
                        var waiting = waiting.makeAsyncIterator()
                        _ = await waiting.next()
                        read.cancel()
                        _ = await read.result
                    }
                }
            } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
            let server = try await TestProjserver.start(commands: commands)
            defer { await server.close() }
            let input = DataChannel()
            let connection = try await server.connect()
            defer { connection.close() }
            let task = Task {
                try await withDependencies {
                    let commandInput = CommandInput(channel: input)
                    $0.input = CommandInput(read: { limit in
                        wait.yield(())
                        defer { stop.yield(()) }
                        return try await commandInput.read(upTo: limit)
                    })
                    $0.out.write = { _, _, _ in }
                } operation: {
                    try await ProjserverClient(options: ProjserverServerOptions())
                        .invokeCommand(arguments: cancel ? ["slow"] : [], connection: connection)
                }
            }
            if cancel {
                var waitingIterator = waiting.makeAsyncIterator()
                #expect(await waitingIterator.next() != nil)
                task.cancel()
                do {
                    try await task.value
                    Issue.record("Expected cancellation")
                } catch is CancellationError {}
            } else {
                try await task.value
            }
            var stoppedIterator = stopped.makeAsyncIterator()
            #expect(await stoppedIterator.next() != nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func inputFailureCancelsCommandAndSurfacesLocally() async throws {
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        let (prompted, prompt) = AsyncStream.makeStream(of: Void.self)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                defer { end.yield(()) }
                _ = try await Console.prompt("Waiting: ")
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        try await withDependencies {
            $0.input = CommandInput(read: { _ in
                var prompted = prompted.makeAsyncIterator()
                _ = await prompted.next()
                throw Console.Error("Broken stdin")
            })
            $0.out.write = { _, _, _ in prompt.yield(()) }
        } operation: {
            do {
                try await ProjserverClient(options: ProjserverServerOptions())
                    .invokeCommand(arguments: [], connection: connection)
                Issue.record("Expected the input error")
            } catch let error as Console.Error {
                #expect(error.description == "Broken stdin")
            }
        }
        var endedIterator = ended.makeAsyncIterator()
        #expect(await endedIterator.next() != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func clientPreservesArbitraryOutputBytes() async throws {
        // Include invalid UTF-8, NULs, and a valid character split between chunks.
        let chunks = [Data([0, 255, 128, 0xC3]), Data([0xA9, 10]) + Data(repeating: 254, count: 150_000)]
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                @Dependency(\.out) var output
                for chunk in chunks {
                    output.write(chunk, .stdout, true)
                    output.write(chunk, .stderr, false)
                }
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        let (received, continuation) = AsyncStream.makeStream(of: ProjserverResponsePacket.self)
        try await withDependencies {
            $0.input = CommandInput(read: { _ in nil })
            $0.out.write = { data, stream, flush in
                #expect(flush)
                continuation.yield(.output(id: 1, data: data, stream: stream))
            }
        } operation: {
            try await ProjserverClient(options: ProjserverServerOptions())
                .invokeCommand(arguments: [], connection: connection)
        }
        continuation.finish()
        var packets: [ProjserverResponsePacket] = []
        for await packet in received { packets.append(packet) }
        #expect(packets == chunks.flatMap { chunk in
            [.output(id: 1, data: chunk, stream: .stdout), .output(id: 1, data: chunk, stream: .stderr)]
        })
    }

    @Test(.timeLimit(.minutes(1)))
    func clientPreservesArbitraryInputBytes() async throws {
        let bytes = Data([0, 255, 128, 10]) + Data(repeating: 254, count: 150_000)
        let input = DataChannel()
        for offset in stride(from: 0, to: bytes.count, by: DispatchInput.defaultChunkSize) {
            input.write(bytes.subdata(in: offset..<min(offset + DispatchInput.defaultChunkSize, bytes.count)))
        }
        input.finish(error: nil)
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in
                @Dependency(\.input) var input
                var received = Data()
                while let chunk = try await input.read() { received.append(chunk) }
                #expect(received == bytes)
            }
        } operation: { Projserver(identity: ProjserverIdentity(baseVersion: "test")) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        defer { connection.close() }
        try await withDependencies {
            $0.input = CommandInput(channel: input)
        } operation: {
            try await ProjserverClient(options: ProjserverServerOptions())
                .invokeCommand(arguments: [], connection: connection)
        }
    }
}

private struct InlineProjserverCommand: ProjserverCommand {
    @OptionGroup var projserverOptions: ProjserverOptions

    func run() async throws {
        @Dependency(\.projserverCommandRunner) var runner
        try await runner.run(["inline"])
    }
}

extension AsyncThrowingStream<ProjserverResponsePacket, any Error>.Iterator {
    /// The next packet other than a request for input. How many of those a command sends depends on
    /// whether its input arrives before it's read.
    mutating func nextResponse() async throws -> ProjserverResponsePacket? {
        while let packet = try await next() {
            if case .inputRequest = packet { continue }
            return packet
        }
        return nil
    }
}

struct TestProjserver: Sendable {
    let commands: Projserver
    let channel: any Channel
    let directory: URL

    let endpoint: ProjserverEndpoint

    static func start(commands: Projserver, sendHello: Bool = true) async throws -> Self {
        let directory = URL(filePath: "/tmp/xtool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let channel = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                guard sendHello else { return channel.eventLoop.makeSucceededFuture(()) }
                return ProjserverServerConnection.install(on: channel).map { connection in
                    _ = Task { await commands.serve(connection) }
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        await commands.setListener(channel)
        return Self(
            commands: commands, channel: channel, directory: directory,
            endpoint: ProjserverEndpoint(
                port: try #require(channel.localAddress?.port), authentication: await commands.authentication,
                project: "/workspace"
            )
        )
    }

    func connect() async throws -> ProjserverClientConnection {
        try await connectServer().connection
    }

    func connectServer() async throws -> ProjserverClient.ConnectedServer {
        try await ProjserverClient(options: ProjserverServerOptions()).connect(to: endpoint)
    }

    func connectRaw() async throws -> ProjserverClientConnection {
        try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .connect(host: "127.0.0.1", port: endpoint.port) { ProjserverClientConnection.install(on: $0) }
    }

    func close() async {
        try? await channel.close().get()
        await commands.close()
        try? FileManager.default.removeItem(at: directory)
    }
}
