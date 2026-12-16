import XCLIUtils
import Projserver
import Foundation
import XKit
import ArgumentParser
import XUtils
import Dependencies
@_spi(SourceKitLSP) import SKLogging

public enum XTool {
    public static func run(arguments: [String]? = nil) async throws {
        ProcessEnvironment.captureLaunchEnvironment()
        configureLogging()
        do {
            try validateEnvironment()
        } catch {
            XToolCommand.exit(withError: error)
        }
        TemporaryDirectory.prepare()
        await XToolCommand.runCLI(arguments)
    }
}

extension XTool {
    /// Rejects settings that every command depends on, before anything uses them.
    static func validateEnvironment() throws {
        // A project server runs in a different directory from its clients, so they wouldn't agree on
        // what a relative path refers to.
        let key = ConfigurationKey.xtoolTemporaryDirectory
        if let path = d.configuration[key], !path.isEmpty, !path.hasPrefix("/") {
            throw Console.Error("\(key) must be an absolute path; got '\(path)'")
        }
    }
}

struct XToolCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xtool",
        abstract: "Cross-platform Xcode replacement",
        version: "xtool \(XTool.version)",
        subcommands: [
            EmulateToolCommand.self,
            // deprecated
            SDKCommand.self,
        ],
        groupedSubcommands: [
            CommandGroup(
                name: "Configuration",
                subcommands: [
                    SetupCommand.self,
                    AuthCommand.self,
                    XcodeCommand.self,
                    MetalToolchainCommand.self,
                    DarwinToolchainCommand.self,
                ]
            ),
            CommandGroup(
                name: "Development",
                subcommands: [
                    NewCommand.self,
                    DevCommand.self,
                    DSCommand.self,
                    ProjserverControlCommand.self,
                ]
            ),
            CommandGroup(
                name: "Device",
                subcommands: [
                    DevicesCommand.self,
                    InstallCommand.self,
                    UninstallCommand.self,
                    LaunchCommand.self,
                ]
            )
        ]
    )
}

extension XToolCommand {
    static func runCLI(_ arguments: [String]? = nil) async {
        let arguments = arguments ?? Array(CommandLine.arguments.dropFirst())
        let (canStart, cont) = AsyncStream.makeStream(of: Never.self)
        let task = Task {
            for await _ in canStart {}
            guard !Task.isCancelled else { return }
            do {
                @Dependency(\.shutdownRegistry) var shutdownRegistry
                defer { await shutdownRegistry.shutdown() }
                try await self.runCLICommand(arguments: arguments)
            } catch where error is CancellationError || Task.isCancelled {
                d.out.print("Cancelled.", stream: .stderr)
                self.exit()
            } catch {
                printDebugDetails(of: error)
                self.exit(withError: error)
            }
        }

        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT)
        source.setEventHandler { task.cancel() }
        source.resume()

        cont.finish()

        await task.value
    }

    static func runCLICommand(arguments: [String]) async throws {
        var command = try await self.asyncParseAsRoot(arguments)
        if let serverCommand = command as? ProjserverCommand {
            try await serverCommand.dispatch(arguments: arguments)
        } else if var asyncCommand = command as? AsyncParsableCommand {
            try await asyncCommand.run()
        } else {
            try command.run()
        }
    }

    // When the projserver receives a command, it delegates to this function to run it
    static func runProjserverCommand(arguments: [String]) async throws {
        do {
            var command = try await XToolCommand.asyncParseAsRoot(arguments)
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            // The client only finds out the exit code, so this has to be printed here.
            if !(error is CancellationError || Task.isCancelled) { printDebugDetails(of: error) }
            throw error
        }
    }

    /// Prints everything we know about `error`, if the user asked for that.
    private static func printDebugDetails(of error: any Error) {
        // An exit code has no details: whatever threw it (e.g. a command on a project server) has already
        // explained the error.
        guard d.configuration[.debugErrors] != nil, !(error is ExitCode) else { return }
        d.out.print("ERROR DETAILS:")
        d.out.print(String(reflecting: error))
    }
}

extension ProjserverCommandRunner: DependencyKey {
    package static var liveValue: Self {
        Self(
            version: XTool.version,
            run: XToolCommand.runProjserverCommand,
            describeError: { (XToolCommand.exitCode(for: $0).rawValue, XToolCommand.fullMessage(for: $0)) }
        )
    }
}

extension XTool {
    fileprivate static func configureLogging() {
        // SKLogging (for swift-tools-protocols)
        LoggingScope.configureDefaultLoggingSubsystem("sh.xtool")
        LogConfig.logLevel = .default
        // xtool
        Signposter.setup()
    }
}
