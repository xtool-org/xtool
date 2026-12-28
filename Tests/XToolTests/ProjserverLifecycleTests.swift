@testable import XCLIUtils
@testable import Projserver
@testable import XToolSupport
import ArgumentParser
import Dependencies
import Foundation
import NIOCore
import NIOPosix
import Testing
import XUtils

struct ProjserverLifecycleTests {
    private let identity = ProjserverIdentity(baseVersion: "1.0.0")

    @Test
    func detachedLaunchArgumentsSelectForegroundServer() async throws {
        let command = try await XToolCommand.asyncParseAsRoot(
            ProjserverRunCommand.detachedArguments + ["--project", "/workspace"]
        )
        let server = try #require(command as? ProjserverRunCommand)
        #expect(server.detached)
        #expect(server.project == "/workspace")
    }

    @Test
    func idleTimeoutComesFromTheEnvironment() throws {
        func timeout(_ value: String?) throws -> Duration? {
            try withDependencies {
                $0.rawCommandEnvironment = ProcessEnvironment(variables: value.map { ["XTL_IDLE_TIMEOUT": $0] } ?? [:])
            } operation: {
                try ProjserverRunCommand.idleTimeout()
            }
        }
        #expect(try timeout(nil) == ProjserverRunCommand.defaultIdleTimeout)
        #expect(try timeout("") == ProjserverRunCommand.defaultIdleTimeout)
        #expect(try timeout("60") == .seconds(60))
        #expect(try timeout("0") == nil)
        #expect(throws: Console.Error.self) { try timeout("-1") }
        #expect(throws: Console.Error.self) { try timeout("1h") }
    }

    @Test(.timeLimit(.minutes(1)))
    func idleServerShutsDown() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in }
            $0.continuousClock = ImmediateClock()
        } operation: { Projserver(identity: identity, idleTimeout: .seconds(60)) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        // a server that's never used still exits
        try await server.channel.closeFuture.get()
    }

    @Test(.timeLimit(.minutes(1)))
    func connectedServerStaysUpUntilIdle() async throws {
        let clock = TestClock()
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in }
            $0.continuousClock = clock
        } operation: { Projserver(identity: identity, idleTimeout: .seconds(60)) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        try await connection.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        var packets = connection.packets.makeAsyncIterator()
        #expect(try await packets.next() == .finished(id: 1, result: .exited(code: 0)))
        // e.g. a build server keeps its connection open
        await clock.advance(by: .seconds(120))
        #expect(server.channel.isActive)
        let replacement = try await server.connect()
        connection.close()
        await clock.advance(by: .seconds(120))
        #expect(server.channel.isActive)
        replacement.close()
        // the idle timer starts once the server notices the disconnection
        while server.channel.isActive {
            await clock.advance(by: .seconds(60))
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func matchingServerRemainsAvailable() async throws {
        let commands = withDependencies {
            $0.projserverCommandRunner.run = { _ in }
        } operation: { Projserver(identity: identity) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connected = try await server.connectServer()
        let connection = connected.connection
        defer { connection.close() }
        #expect(try await ProjserverClient(options: ProjserverServerOptions()).prepareConnection(connected, identity: identity))
        try await connection.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        var packets = connection.packets.makeAsyncIterator()
        #expect(try await packets.next() == .finished(id: 1, result: .exited(code: 0)))
        #expect(server.channel.isActive)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func staleOrExplicitlyRestartedServerCancelsCommandsAndCleansUpOnce(restart: Bool) async throws {
        let events = LifecycleEvents()
        let registry = ShutdownRegistry()
        let (work, finishWork) = AsyncStream.makeStream(of: Void.self)
        let (cleanup, finishCleanup) = AsyncStream.makeStream(of: Void.self)
        let (cleaning, startedCleanup) = AsyncStream.makeStream(of: Void.self)
        registry.register {
            await events.append("cleanup-started")
            startedCleanup.yield(())
            var cleanup = cleanup.makeAsyncIterator()
            _ = await cleanup.next()
            await events.append("cleanup-finished")
        }
        let commands = withDependencies {
            $0.shutdownRegistry = registry
            $0.projserverCommandRunner.run = { _ in
                defer { await events.append("command-finished") }
                d.out.print("started", terminator: "")
                var work = work.makeAsyncIterator()
                _ = await work.next()
                try Task.checkCancellation()
            }
        } operation: { Projserver(identity: identity) }
        let server = try await TestProjserver.start(commands: commands)
        defer {
            // closing waits for these
            finishWork.finish()
            finishCleanup.finish()
            await server.close()
        }
        let active = try await server.connect()
        defer { active.close() }
        var packets = active.packets.makeAsyncIterator()
        try await active.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        #expect(try await packets.next() == .output(id: 1, data: Data("started".utf8), stream: .stdout))

        let first = try await server.connectServer()
        let second = try await server.connectServer()
        let replacement = restart ? identity : ProjserverIdentity(baseVersion: "v2")
        let (firstWaiter, secondWaiter) = withDependencies {
            $0.out = CommandOutput { _, _, _ in }
        } operation: {
            (
                Task {
                    try await ProjserverClient(options: ProjserverServerOptions())
                        .prepareConnection(first, identity: replacement, restart: restart)
                },
                Task {
                    try await ProjserverClient(options: ProjserverServerOptions())
                        .prepareConnection(second, identity: replacement, restart: restart)
                }
            )
        }
        defer { firstWaiter.cancel(); secondWaiter.cancel() }
        try await waitForDraining(server)
        // A late run is rejected while the server is still cleaning up.
        let late = try await server.connect()
        try await late.send(.run(id: 99, arguments: [], workingDirectory: "/")).get()
        var latePackets = late.packets.makeAsyncIterator()
        #expect(try await latePackets.next() == nil)

        #expect(try await packets.next() == .finished(id: 1, result: .cancelled))
        var cleaningIterator = cleaning.makeAsyncIterator()
        #expect(await cleaningIterator.next() != nil)
        #expect(await events.values == ["command-finished", "cleanup-started"])
        #expect(first.connection.channel.isActive && second.connection.channel.isActive)
        finishCleanup.finish()
        #expect(try await !firstWaiter.value)
        #expect(try await !secondWaiter.value)
        try await server.channel.closeFuture.get()
        #expect(await events.values == ["command-finished", "cleanup-started", "cleanup-finished"])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingShutdownWaitDoesNotInterruptCommandTeardown() async throws {
        let (work, finishWork) = AsyncStream.makeStream(of: Void.self)
        let (teardown, finishTeardown) = AsyncStream.makeStream(of: Never.self)
        let teardownTask = Task { for await _ in teardown {} }
        let commands = withDependencies {
            $0.shutdownRegistry = ShutdownRegistry()
            $0.projserverCommandRunner.run = { _ in
                defer { await teardownTask.value }
                d.out.print("started", terminator: "")
                var work = work.makeAsyncIterator()
                _ = await work.next()
                try Task.checkCancellation()
            }
        } operation: { Projserver(identity: identity) }
        let server = try await TestProjserver.start(commands: commands)
        defer {
            // closing waits for these
            finishWork.finish()
            finishTeardown.finish()
            await server.close()
        }
        let active = try await server.connect()
        defer { active.close() }
        var packets = active.packets.makeAsyncIterator()
        try await active.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        #expect(try await packets.next() == .output(id: 1, data: Data("started".utf8), stream: .stdout))
        let waiter = try await server.connect()
        let shutdown = Task { try await ProjserverClient(options: ProjserverServerOptions()).shutdown(waiter) }
        defer { shutdown.cancel() }
        try await waitForDraining(server)
        shutdown.cancel()
        do {
            try await shutdown.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(active.channel.isActive)
        finishTeardown.finish()
        #expect(try await packets.next() == .finished(id: 1, result: .cancelled))
        try await server.channel.closeFuture.get()
    }

    @Test(.timeLimit(.minutes(1)))
    func explicitShutdownWaitsForCleanup() async throws {
        let registry = ShutdownRegistry()
        let events = LifecycleEvents()
        registry.register { await events.append("cleanup") }
        let commands = withDependencies {
            $0.shutdownRegistry = registry
        } operation: { Projserver(identity: identity) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let connection = try await server.connect()
        try await ProjserverClient(options: ProjserverServerOptions()).shutdown(connection)
        #expect(await events.values == ["cleanup"])
        try await server.channel.closeFuture.get()
    }

    /// The server can exit just as we ask it to, e.g. if another client already did.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func shutdownToleratesDisconnection(beforeRequest: Bool) async throws {
        try await withFakeServer { connection in
            // the client has to finish connecting before we can disconnect it
            var packets = connection.packets.makeAsyncIterator()
            #expect(try await packets.next() == (beforeRequest ? .cancel(id: 1) : .shutdown))
            // makes closing the connection reset it
            try await (connection.channel as? any SocketOptionProvider)?
                .setSoLinger(linger(l_onoff: 1, l_linger: 0)).get()
            connection.close()
        } operation: { connection in
            if beforeRequest {
                try await connection.send(.cancel(id: 1)).get()
                try? await connection.channel.closeFuture.get()
            }
            try await ProjserverClient(options: ProjserverServerOptions()).shutdown(connection)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownReportsProtocolErrors() async throws {
        try await withFakeServer { connection in
            try await connection.send(.authenticated).get()
        } operation: { connection in
            await #expect(throws: Console.Error.self) {
                try await ProjserverClient(options: ProjserverServerOptions()).shutdown(connection)
            }
        }
    }

    /// Runs `operation` with a connection to a server that handles it with `serve`.
    private func withFakeServer(
        serve: @escaping @Sendable (ProjserverServerConnection) async throws -> Void,
        operation: (ProjserverClientConnection) async throws -> Void
    ) async throws {
        let server = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                ProjserverServerConnection.install(on: channel).map { connection in
                    _ = Task { try await serve(connection) }
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { try? await server.close().get() }
        let port = try #require(server.localAddress?.port)
        let connection = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .connect(host: "127.0.0.1", port: port) { ProjserverClientConnection.install(on: $0) }
        defer { connection.close() }
        try await operation(connection)
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownCancelsAllCommandsBeforeCleanup() async throws {
        let events = LifecycleEvents()
        let registry = ShutdownRegistry()
        let (work, finishWork) = AsyncStream.makeStream(of: Never.self)
        defer { finishWork.finish() }
        registry.register { await events.append("cleanup") }
        let commands = withDependencies {
            $0.shutdownRegistry = registry
            $0.projserverCommandRunner.run = { arguments in
                if arguments == ["persistent"] {
                    d.out.print("started", terminator: "")
                    defer { await events.append("persistent-finished") }
                    _ = try await d.input.read()
                    Issue.record("Persistent input should have been cancelled")
                } else {
                    defer { await events.append("build-finished") }
                    d.out.print("started", terminator: "")
                    for await _ in work {}
                    try Task.checkCancellation()
                }
            }
        } operation: { Projserver(identity: identity) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let persistent = try await server.connect()
        let build = try await server.connect()
        defer { persistent.close(); build.close() }
        var persistentPackets = persistent.packets.makeAsyncIterator()
        var buildPackets = build.packets.makeAsyncIterator()
        try await persistent.send(.run(id: 1, arguments: ["persistent"], workingDirectory: "/")).get()
        try await build.send(.run(id: 1, arguments: ["build"], workingDirectory: "/")).get()
        #expect(try await persistentPackets.next() == .output(id: 1, data: Data("started".utf8), stream: .stdout))
        #expect(try await persistentPackets.next() == .inputRequest(id: 1))
        #expect(try await buildPackets.next() == .output(id: 1, data: Data("started".utf8), stream: .stdout))

        let waiter = try await server.connect()
        let shutdown = Task { try await ProjserverClient(options: ProjserverServerOptions()).shutdown(waiter) }
        defer { shutdown.cancel() }
        #expect(try await persistentPackets.next() == .finished(id: 1, result: .cancelled))
        #expect(try await buildPackets.next() == .finished(id: 1, result: .cancelled))
        try await shutdown.value
        try await server.channel.closeFuture.get()
        let recorded = await events.values
        #expect(Set(recorded.dropLast()) == ["persistent-finished", "build-finished"])
        #expect(recorded.last == "cleanup")
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownDoesNotWaitForClientsThatStopReading() async throws {
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        let commands = withDependencies {
            $0.shutdownRegistry = ShutdownRegistry()
            $0.projserverFlushTimeout = .milliseconds(200)
            $0.projserverCommandRunner.run = { _ in
                // more than the socket can buffer
                for _ in 0..<8 { d.out.write(Data(count: 4 * 1024 * 1024), .stdout, false) }
                finish.yield(())
            }
        } operation: { Projserver(identity: identity) }
        let server = try await TestProjserver.start(commands: commands)
        defer { await server.close() }
        let suspended = try await server.connect()
        defer { suspended.close() }
        try await suspended.channel.setOption(.autoRead, value: false).get()
        try await suspended.send(.run(id: 1, arguments: [], workingDirectory: "/")).get()
        var finishedIterator = finished.makeAsyncIterator()
        #expect(await finishedIterator.next() != nil)
        try await ProjserverClient(options: ProjserverServerOptions()).shutdown(try await server.connect())
        try await server.channel.closeFuture.get()
    }

    @Test(.timeLimit(.minutes(1)))
    func unresponsiveServerIsReported() async throws {
        let caches = URL(filePath: "/tmp/xtool-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: caches) }
        let printed = LockIsolated("")
        try await withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": caches.path])
            $0.out = CommandOutput { data, _, _ in printed.withValue { $0 += String(decoding: data, as: UTF8.self) } }
        } operation: {
            let client = ProjserverClient(options: ProjserverServerOptions(), project: URL(filePath: "/workspace"))

            // checking on a server that never ran doesn't leave anything behind
            try await client.shutdown()
            #expect(try await !client.status())
            #expect(printed.value == "Project server for /workspace is not running\n")
            #expect(!FileManager.default.fileExists(atPath: caches.path))

            try FileManager.default.createDirectory(at: client.directory, withIntermediateDirectories: true)
            let lock = try XUtils.FileDescriptor.open(
                FilePath(client.lockURL.path), .readWrite, options: [.create, .closeOnExec],
                permissions: [.ownerRead, .ownerWrite]
            )
            defer { try? lock.close() }
            #expect(try lock.tryLock(mode: .exclusive))
            // nothing can listen on port 1 without privileges
            try ProjserverEndpoint(port: 1, authentication: .init(), project: "/workspace", pid: 1234)
                .write(to: client.endpointURL)
            printed.setValue("")
            async let isRunning = client.status()
            do {
                try await client.shutdown()
                Issue.record("Expected an error")
            } catch let error as Console.Error {
                #expect(error.description.contains("isn't responding"))
            }
            #expect(try await isRunning)
            #expect(printed.value.contains("Project server is not responding"))
            #expect(printed.value.contains("  PID: 1234\n"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func statusIncludesTheProcessID() async throws {
        let caches = URL(filePath: "/tmp/xtool-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: caches) }
        let server = try await TestProjserver.start(commands: Projserver(identity: identity))
        defer { await server.close() }
        let printed = LockIsolated("")
        try await withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": caches.path])
            $0.out = CommandOutput { data, _, _ in printed.withValue { $0 += String(decoding: data, as: UTF8.self) } }
        } operation: {
            let client = ProjserverClient(options: ProjserverServerOptions(), project: URL(filePath: "/workspace"))
            try FileManager.default.createDirectory(at: client.directory, withIntermediateDirectories: true)
            var endpoint = server.endpoint
            endpoint.pid = 1234
            try endpoint.write(to: client.endpointURL)
            #expect(try await client.status())
            #expect(printed.value.contains("Project server is running"))
            #expect(printed.value.contains("  PID: 1234\n"))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func helloHasABoundedWait() async throws {
        let server = try await TestProjserver.start(commands: Projserver(identity: identity), sendHello: false)
        defer { await server.close() }
        let connection = try await server.connectRaw()
        do {
            _ = try await withDependencies {
                $0.projserverHandshakeTimeout = .milliseconds(200)
            } operation: {
                try await ProjserverClient(options: ProjserverServerOptions()).receiveHello(connection)
            }
            Issue.record("Expected hello timeout")
        } catch let error as Console.Error {
            #expect(error.description == "Timed out waiting for project server hello")
        }
        try await connection.channel.closeFuture.get()
    }

    private func waitForDraining(_ server: TestProjserver) async throws {
        for _ in 0..<1000 {
            let connected = try await server.connectServer()
            defer { connected.connection.close() }
            if connected.isDraining { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw Console.Error("Server did not begin draining")
    }
}

private actor LifecycleEvents {
    var values: [String] = []

    func append(_ value: String) { values.append(value) }
}
