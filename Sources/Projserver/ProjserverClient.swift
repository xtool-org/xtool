import XCLIUtils
import Foundation
import ArgumentParser
import Dependencies
import ConcurrencyExtras
import NIOCore
import NIOPosix
import XUtils

package actor ProjserverClient {
    let options: ProjserverServerOptions
    /// The project whose server this client talks to.
    nonisolated let project: URL
    /// Where that server keeps its endpoint, lock and log.
    nonisolated let directory: URL
    var didLogStartMessage = false

    /// A client for the server of the project in the working directory.
    package init(options: ProjserverServerOptions) {
        @Dependency(\.workingDirectory) var workingDirectory
        self.init(options: options, project: workingDirectory)
    }

    init(options: ProjserverServerOptions, project: URL) {
        // Each project has its own server, so that each can have its own environment, and so that a
        // project's memory is reclaimed when its server exits.
        self.init(options: options, project: project, directory: d.projectCacheDirectory(for: project))
    }

    private init(options: ProjserverServerOptions, project: URL, directory: URL) {
        self.options = options
        self.project = project.canonicalProjectDirectory
        self.directory = directory
    }

    private enum HandshakeError: Error {
        case disconnected
        case authenticationFailed
    }

    struct ConnectedServer: Sendable {
        var connection: ProjserverClientConnection
        var identity: ProjserverIdentity
        var isDraining: Bool
        var port: Int
        var pid: Int32
    }

    static func endpointURL(in directory: URL) -> URL { directory.appending(path: "projserver.json") }
    /// Locked by the project's server for as long as it's running.
    package static func lockURL(in directory: URL) -> URL { directory.appending(path: "projserver.lock") }

    nonisolated var endpointURL: URL { Self.endpointURL(in: directory) }
    nonisolated var lockURL: URL { Self.lockURL(in: directory) }
    nonisolated var logURL: URL { directory.appending(path: "projserver.log") }

    /// Clients for every server that has published an endpoint, whether or not it's still running.
    static func allServers(options: ProjserverServerOptions) -> [ProjserverClient] {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: d.projectCachesDirectory, includingPropertiesForKeys: nil
        )) ?? []
        return directories.sorted { $0.path < $1.path }.compactMap { directory in
            guard let endpoint = try? ProjserverEndpoint.read(from: endpointURL(in: directory)) else { return nil }
            return ProjserverClient(options: options, project: URL(filePath: endpoint.project), directory: directory)
        }
    }

    /// Shuts down every project's server, and waits for them to clean up.
    package static func shutdownAll(options: ProjserverServerOptions) async throws {
        try await withThrowingTaskGroup { group in
            for client in allServers(options: options) {
                group.addTask { try await client.shutdown() }
            }
            try await group.waitForAll()
        }
    }

    package func up(restart: Bool = false) async throws {
        let connection = try await connectOrSpawn(restart: restart)
        connection.close()
    }

    package func invokeCommand(arguments: [String], restart: Bool = false) async throws {
        let connection = try await connectOrSpawn(restart: restart)
        defer { connection.close() }
        try await invokeCommand(arguments: arguments, connection: connection)
    }

    func invokeCommand(arguments: [String], connection: ProjserverClientConnection) async throws {
        @Dependency(\.out) var outputDep
        @Dependency(\.input) var inputDep
        let output = outputDep
        let input = inputDep
        try Task.checkCancellation()
        @Dependency(\.workingDirectory) var workingDirectory
        @Dependency(\.rawCommandEnvironment) var environment
        let id = connection.nextCommandID()
        try await connection.send(.run(
            id: id,
            arguments: arguments,
            workingDirectory: workingDirectory.path,
            environment: environment.variables()
        )).get()
        let inputError = LockIsolated<(any Error)?>(nil)
        let (inputRequests, inputRequested) = AsyncStream.makeStream(of: Void.self)
        let forwarding = Task { [input] in
            do {
                try await Self.forwardInput(input, requests: inputRequests, id: id, connection: connection)
            } catch where Task.isCancelled {
                // Completion and caller cancellation stop the stdin reader.
            } catch {
                inputError.setValue(error)
                connection.send(.cancel(id: id)).whenFailure { _ in connection.close() }
            }
        }
        defer {
            forwarding.cancel()
            await forwarding.value
        }
        // Keep reading after caller cancellation until the server acknowledges it. Cancelling
        // the stream reader itself would close the socket before the cancel packet is flushed.
        let response = Task {
            for try await packet in connection.packets {
                switch packet {
                case .output(let commandID, let data, let stream) where commandID == id:
                    output.write(data, stream, true)
                case .inputRequest(let commandID) where commandID == id:
                    inputRequested.yield(())
                case .finished(let commandID, let result) where commandID == id:
                    return result
                default:
                    throw Console.Error("Unexpected project server packet")
                }
            }
            throw Console.Error("Project server disconnected before the command finished")
        }
        let result = try await withTaskCancellationHandler {
            try await response.value
        } onCancel: {
            forwarding.cancel()
            connection.send(.cancel(id: id)).whenFailure { _ in connection.close() }
        }
        try Task.checkCancellation()
        if let error = inputError.value { throw error }
        switch result {
        case .exited(let code):
            if code != 0 { throw ExitCode(code) }
        case .cancelled:
            throw CancellationError()
        }
    }

    /// Sends a chunk of `input` for each of the command's requests, until the input ends.
    private static func forwardInput(
        _ input: CommandInput,
        requests: AsyncStream<Void>,
        id: Int,
        connection: ProjserverClientConnection
    ) async throws {
        for await _ in requests {
            try Task.checkCancellation()
            let data = try await input.read()
            try Task.checkCancellation()
            try await connection.sendCancellable(.input(id: id, data: data))
            if data == nil { return }
        }
    }

    func connect(to endpoint: ProjserverEndpoint) async throws -> ConnectedServer {
        @Dependency(\.projserverConnectTimeout) var timeout
        let connection = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .connectTimeout(TimeAmount(timeout))
            .connect(host: "127.0.0.1", port: endpoint.port) { ProjserverClientConnection.install(on: $0) }
        do {
            let hello = try await receiveHello(connection)
            guard hello.token == endpoint.authentication.serverToken else {
                throw HandshakeError.authenticationFailed
            }
            try await connection.sendCancellable(.authenticate(token: endpoint.authentication.clientToken))
            guard case .authenticated = try await receivePacket(connection, expecting: "authentication") else {
                throw HandshakeError.authenticationFailed
            }
            return ConnectedServer(
                connection: connection, identity: hello.identity, isDraining: hello.isDraining,
                port: endpoint.port, pid: endpoint.pid
            )
        } catch {
            connection.close()
            try Task.checkCancellation()
            throw error
        }
    }

    func receiveHello(
        _ connection: ProjserverClientConnection
    ) async throws -> (identity: ProjserverIdentity, isDraining: Bool, token: String) {
        guard case .hello(let identity, let isDraining, let token) = try await receivePacket(connection, expecting: "hello") else {
            connection.close()
            throw Console.Error("Expected project server hello")
        }
        return (identity, isDraining, token)
    }

    private func receivePacket(
        _ connection: ProjserverClientConnection, expecting name: String
    ) async throws -> ProjserverResponsePacket {
        @Dependency(\.projserverHandshakeTimeout) var timeoutDep
        let timeout = timeoutDep
        do {
            return try await withThrowingTaskGroup(of: ProjserverResponsePacket.self) { group in
                group.addTask {
                    var packets = connection.packets.makeAsyncIterator()
                    guard let packet = try await packets.next() else { throw HandshakeError.disconnected }
                    return packet
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw Console.Error("Timed out waiting for project server \(name)")
                }
                defer { group.cancelAll() }
                guard let packet = try await group.next() else { throw CancellationError() }
                return packet
            }
        } catch {
            connection.close()
            try Task.checkCancellation()
            throw error
        }
    }

    /// Returns false after a stale or draining server has finished shutting down.
    func prepareConnection(
        _ server: ConnectedServer,
        identity: ProjserverIdentity,
        restart: Bool = false
    ) async throws -> Bool {
        let mismatch = server.identity.mismatch(expected: identity)
        if mismatch == nil, !server.isDraining, !restart { return true }
        if !server.isDraining {
            if restart {
                logStartMessage("Restarting project server...")
            } else if let mismatch {
                logStartMessage("Restarting project server (\(mismatch))...")
            }
        }
        try await shutdown(server.connection, isDraining: server.isDraining)
        return false
    }

    /// Shuts down the server, if it's running, and waits for it to clean up.
    package func shutdown() async throws {
        let server: ConnectedServer
        switch try await findServer() {
        case .notRunning: return
        case .notResponding:
            throw Console.Error("""
            The project server for \(project.path) is running but isn't responding. \
            See \(logURL.path)
            """)
        case .connected(let connected): server = connected
        }
        defer { server.connection.close() }
        try await shutdown(server.connection, isDraining: server.isDraining)
        try await waitForLockRelease()
    }

    /// Prints the server's status. Returns whether it's running.
    ///
    /// - Parameters:
    ///   - listItem: Whether to print the status as an item in a list of servers, which
    ///     omits servers that aren't running.
    ///   - separated: Whether to print a blank line first, if the server is running.
    @discardableResult
    func status(listItem: Bool = false, separated: Bool = false) async throws -> Bool {
        let state: String
        let pid: Int32?
        var details: [String] = []
        switch try await findServer() {
        case .notRunning:
            if !listItem { d.out.print("Project server for \(project.path) is not running") }
            return false
        case .notResponding:
            state = "not responding"
            pid = try? ProjserverEndpoint.read(from: endpointURL).pid
        case .connected(let server):
            defer { server.connection.close() }
            let mismatch = server.identity.mismatch(expected: try await ProjserverIdentity.current())
            state = server.isDraining ? "draining" : "running"
            pid = server.pid
            details += [
                "Version: \(server.identity.baseVersion) (\(mismatch.map { "not current: \($0)" } ?? "current"))",
                "Address: 127.0.0.1:\(server.port)",
            ]
        }
        details.append("Directory: \(directory.path)")
        if separated { d.out.print("") }
        if listItem {
            d.out.print("- Project: \(project.path)")
            d.out.print("  State: \(state)")
        } else {
            d.out.print("Project server is \(state)")
            d.out.print("  Project: \(project.path)")
        }
        if let pid { d.out.print("  PID: \(pid)") }
        for line in details { d.out.print("  \(line)") }
        return true
    }

    func shutdown(
        _ connection: ProjserverClientConnection,
        isDraining: Bool = false,
    ) async throws {
        defer { connection.close() }
        do {
            if !isDraining {
                try await connection.sendCancellable(.shutdown)
            }
            try await withTaskCancellationHandler {
                for try await _ in connection.packets {
                    throw Console.Error("Unexpected project server packet during shutdown")
                }
            } onCancel: {
                // Only disconnect this waiter. Command teardown and server cleanup continue.
                connection.close()
            }
        } catch where !Task.isCancelled && error.isProjserverDisconnection {
            // The server can finish shutting down just as we ask it to, e.g. if another client already did.
            // Closing a connection with an unread request resets it, rather than ending it cleanly.
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
    }

    private enum ServerState {
        case notRunning
        /// The server's process is alive, but we can't connect to it.
        case notResponding
        case connected(ConnectedServer)
    }

    /// Connects to the server, distinguishing one that isn't running from one that can't be reached.
    private func findServer() async throws -> ServerState {
        // The server holds its lock for a moment before and after it accepts connections, so give it
        // a chance to finish starting or exiting.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while true {
            if let server = try await connectIfRunning() { return .connected(server) }
            // Don't create the lock (or its directory) just to check it.
            guard FileManager.default.fileExists(atPath: lockURL.path), try !lockIsAvailable() else { return .notRunning }
            guard ContinuousClock.now < deadline else { return .notResponding }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func connectIfRunning() async throws -> ConnectedServer? {
        do {
            return try await connect(to: ProjserverEndpoint.read(from: endpointURL))
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func connectOrSpawn(restart: Bool = false) async throws -> ProjserverClientConnection {
        let identity = try await ProjserverIdentity.current()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clock = ContinuousClock()
        var deadline: ContinuousClock.Instant?
        var spawned = false
        var restartPending = restart
        while true {
            try Task.checkCancellation()
            if let deadline, clock.now >= deadline {
                throw Console.Error("Could not start the project server. See \(logURL.path)")
            }
            if let server = try await connectIfRunning() {
                let restartExisting = restartPending
                restartPending = false
                do {
                    if try await prepareConnection(server, identity: identity, restart: restartExisting) {
                        return server.connection
                    }
                } catch {
                    try Task.checkCancellation()
                    // The old server can exit after completing its authenticated handshake.
                    guard !server.connection.channel.isActive else { throw error }
                }
                // Draining and cleanup have no timeout; begin a new startup attempt afterwards.
                try await waitForLockRelease()
                spawned = false
                deadline = nil
                continue
            }
            if !spawned, try lockIsAvailable() {
                logStartMessage("Starting project server...")
                try spawn()
                restartPending = false
                spawned = true
                deadline = clock.now.advanced(by: .seconds(10))
            } else if deadline == nil {
                // Another client may already have spawned a server that has not published its endpoint yet.
                deadline = clock.now.advanced(by: .seconds(10))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func waitForLockRelease() async throws {
        while true {
            try Task.checkCancellation()
            if try lockIsAvailable() { return }
            // A concurrent client may already have launched the replacement and acquired
            // the lock. Its non-draining hello confirms that the old owner released it.
            if let server = try await connectIfRunning() {
                defer { server.connection.close() }
                if !server.isDraining { return }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func lockIsAvailable() throws -> Bool {
        guard let lock = try FileDescriptor.tryLockingFile(at: lockURL, mode: .exclusive) else { return false }
        try lock.unlockAndClose()
        return true
    }

    private func spawn() throws {
        // the server reads this too, but fail here rather than in the server's log
        _ = try ProjserverRunCommand.idleTimeout()
        let descriptor = try FileDescriptor.open(
            FilePath(logURL.path),
            .writeOnly,
            options: [.create, .append, .closeOnExec],
            permissions: [.ownerRead, .ownerWrite]
        )
        let handle = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: true)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = ProjserverIdentity.executableURL
        process.arguments = ProjserverRunCommand.detachedArguments + ["--project", project.path]
        process.currentDirectoryURL = directory
        // not the process's environment, which this process may have changed
        process.environment = d.rawCommandEnvironment.variables()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.Foundation::run()
    }

    private func logStartMessage(_ message: String) {
        guard !didLogStartMessage else { return }
        didLogStartMessage = true
        d.out.print(message, stream: .stderr)
    }
}
