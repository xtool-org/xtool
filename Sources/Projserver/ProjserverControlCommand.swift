import XCLIUtils
import ArgumentParser
import Dependencies
import Foundation
import NIOCore
import NIOPosix
import XUtils

package struct ProjserverControlCommand: AsyncParsableCommand {
    package static let configuration = CommandConfiguration(
        commandName: "projserver",
        abstract: "Control project servers",
        discussion: """
        xtool spawns a long-lived server for a project when you build it. These \
        commands act on the server for the project in the current directory.
        """,
        subcommands: [
            ProjserverUpCommand.self,
            ProjserverDownCommand.self,
            ProjserverStatusCommand.self,
            ProjserverRunCommand.self,
        ]
    )

    package init() {}
}

struct ProjserverUpCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "up",
        abstract: "Start the project server"
    )

    @Flag(
        help: "Shut down any existing server for the project first"
    ) var restart = false

    @OptionGroup var serverOptions: ProjserverServerOptions

    func run() async throws {
        try await ProjserverClient(options: serverOptions).up(restart: restart)
    }
}

struct ProjserverDownCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "down",
        abstract: "Shut down the project server",
        discussion: "This cancels all active commands and waits for cleanup to finish"
    )

    @Flag(help: "Shut down every project's server") var all = false

    @OptionGroup var serverOptions: ProjserverServerOptions

    func run() async throws {
        guard all else {
            try await ProjserverClient(options: serverOptions).shutdown()
            return
        }
        try await withThrowingTaskGroup { group in
            for client in ProjserverClient.allServers(options: serverOptions) {
                group.addTask { try await client.shutdown() }
            }
            try await group.waitForAll()
        }
    }
}

struct ProjserverStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Get the status of the project server"
    )

    @Flag(help: "Get the status of every project's server") var all = false

    @OptionGroup var serverOptions: ProjserverServerOptions

    func run() async throws {
        guard all else {
            try await ProjserverClient(options: serverOptions).status()
            return
        }
        var running = 0
        for client in ProjserverClient.allServers(options: serverOptions) {
            if try await client.status(listItem: true, separated: running > 0) { running += 1 }
        }
        if running == 0 { d.out.print("No project servers are running") }
    }
}

struct ProjserverRunCommand: AsyncParsableCommand {
    static let detachedArguments = ["projserver", "_run", "--detached"]

    static let configuration = CommandConfiguration(
        commandName: "_run",
        abstract: "Run the project server in the foreground",
        shouldDisplay: false,
    )

    @Flag(help: .hidden) var detached = false

    @Option(help: "The project to serve. Defaults to the current directory.")
    var project: String?

    /// The same as Bazel's and Gradle's defaults.
    static let defaultIdleTimeout = Duration.seconds(3 * 60 * 60)

    /// How long a server waits without clients before exiting, or `nil` to never exit.
    ///
    /// Set with `XTL_IDLE_TIMEOUT=<seconds>`, where 0 means never. Servers read this from the
    /// environment they're started with, which for automatically started servers is that of
    /// the client that started them.
    static func idleTimeout() throws -> Duration? {
        guard let value = d.configuration[.idleTimeout], !value.isEmpty else { return defaultIdleTimeout }
        guard let seconds = Int(value), seconds >= 0 else {
            throw Console.Error("\(ConfigurationKey.idleTimeout) must be a number of seconds, or 0 to never time out; got '\(value)'")
        }
        return seconds == 0 ? nil : .seconds(seconds)
    }

    func run() async throws {
        // Auto-spawned servers must survive Ctrl-C in a client's terminal process group.
        // Foundation normally creates a separate process group already; a group leader
        // cannot call setsid. Only detach when the launcher left us in its own group.
        if detached, getpgrp() != getpid(), setsid() == -1 { throw Errno(rawValue: errno) }

        // Builds run in this process, so it runs in their environment. Do this before anything
        // else might read the environment. Settings (e.g. XTL_TMPDIR) are read from the command
        // environment, so they're unaffected: ours is the one we launched with, and commands
        // see their clients'.
        BuildEnvironment(invokedWith: d.rawCommandEnvironment.variables()).apply()
        try await serve()
    }

    private func serve() async throws {
        let project = (project.map { URL(filePath: $0) } ?? d.workingDirectory).canonicalProjectDirectory
        let directory = d.projectCacheDirectory(for: project)
        let endpointURL = ProjserverClient.endpointURL(in: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Keep the lock file in place so all contenders lock the same inode.
        let lock = try XUtils.FileDescriptor.open(
            FilePath(ProjserverClient.lockURL(in: directory).path),
            .readWrite,
            options: [.create, .closeOnExec],
            permissions: [.ownerRead, .ownerWrite]
        )
        defer { try? lock.close() }
        guard try lock.tryLock(mode: .exclusive) else {
            throw Console.Error("A project server is already running")
        }
        // If the last server crashed, don't let its endpoint be mistaken for ours while we start.
        try? FileManager.default.removeItem(at: endpointURL)

        let commands = Projserver(
            identity: try await ProjserverIdentity.current(),
            idleTimeout: try Self.idleTimeout()
        )
        let server = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                ProjserverServerConnection.install(on: channel).map { connection in
                    _ = Task { await commands.serve(connection) }
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        await commands.setListener(server)
        @Dependency(\.shutdownRegistry) var shutdownRegistry
        // Cleanup and endpoint removal must finish before releasing the process lock.
        defer {
            await commands.close()
            await shutdownRegistry.shutdown()
            try? await server.close().get()
            try? FileManager.default.removeItem(at: endpointURL)
        }
        guard let port = server.localAddress?.port else { throw Console.Error("Missing project server TCP port") }
        try ProjserverEndpoint(port: port, authentication: commands.authentication, project: project.path)
            .write(to: endpointURL)
        d.out.print("Project server for \(project.path) listening at 127.0.0.1:\(port)")
        try await withTaskCancellationHandler {
            try await server.closeFuture.get()
        } onCancel: {
            server.close(promise: nil)
        }
    }
}
