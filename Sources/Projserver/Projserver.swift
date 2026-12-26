import XCLIUtils
import ConcurrencyExtras
import Dependencies
import Foundation
import NIOCore
import NIOPosix
import XUtils

actor Projserver {
    let authentication = ProjserverEndpoint.Authentication()
    private let identity: ProjserverIdentity
    /// How long to wait with no connections or commands before shutting down, if at all.
    private let idleTimeout: Duration?
    private var idleTimer: Task<Void, Never>?
    private var listener: (any Channel)?
    private var shutdownTask: Task<Void, Never>?
    private var isDraining = false

    @Dependency(\.projserverCommandRunner) private var projserverCommandRunner
    @Dependency(\.shutdownRegistry) private var shutdownRegistry
    @Dependency(\.projserverHandshakeTimeout) private var handshakeTimeout
    @Dependency(\.projserverFlushTimeout) private var flushTimeout
    @Dependency(\.continuousClock) private var clock

    init(identity: ProjserverIdentity, idleTimeout: Duration? = nil) {
        self.identity = identity
        self.idleTimeout = idleTimeout
    }

    func setListener(_ listener: any Channel) {
        self.listener = listener
        if isClosed { listener.close(promise: nil) }
        updateIdleTimer()
    }

    private var isIdle: Bool {
        connections.isEmpty && commands.isEmpty && !isDraining && !isClosed
    }

    /// Starts the idle timer if the server became idle, or stops it if it's no longer idle.
    private func updateIdleTimer() {
        guard isIdle, let idleTimeout else {
            idleTimer?.cancel()
            idleTimer = nil
            return
        }
        guard idleTimer == nil else { return }
        idleTimer = Task {
            try? await clock.sleep(for: idleTimeout)
            guard !Task.isCancelled else { return }
            idleTimerFired()
        }
    }

    private func idleTimerFired() {
        idleTimer = nil
        // a client may have connected while the timer was firing
        guard isIdle else { return }
        requestShutdown()
    }

    private struct CommandKey: Hashable {
        var connectionID: ObjectIdentifier
        var id: Int
    }

    private struct Command {
        var task: Task<Void, Never>
        var input: CommandInputBuffer
    }

    /// Input that a command's client has sent, requested from the client as the command reads it.
    private struct CommandInputBuffer {
        let channel = DataChannel()
        /// Whether the client has yet to answer a request. There's only one at a time, so that a
        /// command that stops reading leaves at most a chunk or two unread.
        private let isRequested = LockIsolated(false)

        init(request: @escaping @Sendable () -> Void) {
            channel.onRequest { [isRequested] in
                let shouldRequest = isRequested.withValue { isRequested in
                    defer { isRequested = true }
                    return !isRequested
                }
                if shouldRequest { request() }
            }
        }

        func receive(_ data: Data?) {
            guard let data else {
                channel.finish(error: nil)
                return
            }
            // before waking the reader, which may need more
            isRequested.setValue(false)
            channel.write(data)
        }
    }

    private var connections: [ObjectIdentifier: ProjserverServerConnection] = [:]
    private var commands: [CommandKey: Command] = [:]
    private var isClosed = false

    func serve(_ connection: ProjserverServerConnection) async {
        guard !isClosed else {
            connection.close()
            return
        }
        let connectionID = ObjectIdentifier(connection.channel)
        connections[connectionID] = connection
        updateIdleTimer()
        defer {
            connection.close()
            connections.removeValue(forKey: connectionID)
            for (key, command) in commands where key.connectionID == connectionID {
                command.task.cancel()
                command.input.channel.finish(error: CancellationError())
            }
            updateIdleTimer()
        }
        do {
            try await connection.send(.hello(
                identity: identity, isDraining: isDraining, token: authentication.serverToken
            )).get()
            guard case .authenticate(let token) = try await receiveHandshakePacket(connection),
                  token == authentication.clientToken else {
                throw Console.Error("Project server authentication failed")
            }
            try await connection.send(.authenticated).get()
            for try await packet in connection.packets {
                guard !isClosed else { break }
                try handle(packet, connection: connection)
            }
        } catch {
            // A transport or protocol error terminates only this client's commands.
        }
    }

    private func receiveHandshakePacket(_ connection: ProjserverServerConnection) async throws -> ProjserverRequestPacket {
        let handshakeTimeout = handshakeTimeout
        return try await withThrowingTaskGroup(of: ProjserverRequestPacket.self) { group in
            group.addTask {
                var packets = connection.packets.makeAsyncIterator()
                guard let packet = try await packets.next() else { throw Console.Error("Project server client disconnected") }
                return packet
            }
            group.addTask {
                try await Task.sleep(for: handshakeTimeout)
                throw Console.Error("Timed out waiting for project server handshake")
            }
            defer { group.cancelAll() }
            guard let packet = try await group.next() else { throw CancellationError() }
            return packet
        }
    }

    private func handle(_ packet: ProjserverRequestPacket, connection: ProjserverServerConnection) throws {
        let connectionID = ObjectIdentifier(connection.channel)
        switch packet {
        case .authenticate:
            throw Console.Error("Project server connection is already authenticated")
        case .shutdown:
            requestShutdown()
        case .run(let id, let arguments, let workingDirectory, let environment):
            guard !isDraining else { throw Console.Error("Project server is shutting down") }
            let key = CommandKey(connectionID: connectionID, id: id)
            guard commands[key] == nil else { throw Console.Error("Duplicate project server command ID") }
            let task = Task {
                await runChild(
                    key: key,
                    arguments: arguments,
                    workingDirectory: URL(filePath: workingDirectory, directoryHint: .isDirectory),
                    environment: environment,
                    connection: connection
                )
            }
            commands[key] = Command(task: task, input: CommandInputBuffer {
                connection.send(.inputRequest(id: id)).whenFailure { _ in connection.close() }
            })
        case .cancel(let id):
            if let command = commands[CommandKey(connectionID: connectionID, id: id)] {
                command.task.cancel()
                command.input.channel.finish(error: CancellationError())
            }
        case .input(let id, let data):
            commands[CommandKey(connectionID: connectionID, id: id)]?.input.receive(data)
        }
    }

    private func requestShutdown() {
        guard shutdownTask == nil, !isClosed else { return }
        isDraining = true
        updateIdleTimer()
        let tasks = commands.values.map(\.task)
        for task in tasks { task.cancel() }
        for command in commands.values {
            command.input.channel.finish(error: CancellationError())
        }
        shutdownTask = Task {
            for task in tasks { await task.value }
            await shutdownRegistry.shutdown()
            isClosed = true
            for connection in connections.values { connection.close() }
            listener?.close(promise: nil)
        }
    }

    private func runChild(
        key: CommandKey,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String],
        connection: ProjserverServerConnection
    ) async {
        guard let input = commands[key]?.input.channel else { return }
        let id = key.id
        let result: ProjserverResponsePacket.CommandResult
        do {
            try Task.checkCancellation()
            try await withDependencies(from: self) {
                $0.input = CommandInput(channel: input)
                $0.workingDirectory = workingDirectory
                // commands see their client's environment, not the server's
                $0.rawCommandEnvironment = ProcessEnvironment(variables: environment)
                // Each packet is flushed immediately; the client also always flushes received output.
                $0.out = CommandOutput { data, stream, _ in
                    connection.send(.output(id: id, data: data, stream: stream)).whenFailure { _ in connection.close() }
                }
            } operation: {
                try await projserverCommandRunner.run(arguments)
            }
            try Task.checkCancellation()
            result = .exited(code: 0)
        } catch where error is CancellationError || Task.isCancelled {
            result = .cancelled
        } catch {
            let (code, message) = projserverCommandRunner.describeError(error)
            if !message.isEmpty {
                connection.send(.output(id: id, data: Data((message + "\n").utf8), stream: code == 0 ? .stdout : .stderr))
            }
            result = .exited(code: code)
        }
        // The client considers the command over once it sees the result, so don't request more input.
        input.finish(error: nil)
        await connection.send(.finished(id: id, result: result), waitingUpTo: flushTimeout)
        commands.removeValue(forKey: key)
        updateIdleTimer()
    }

    func close() async {
        isClosed = true
        updateIdleTimer()
        let tasks = commands.values.map(\.task)
        for task in tasks { task.cancel() }
        for command in commands.values { command.input.channel.finish(error: CancellationError()) }
        for connection in connections.values { connection.close() }
        for task in tasks { await task.value }
        await shutdownTask?.value
    }
}
