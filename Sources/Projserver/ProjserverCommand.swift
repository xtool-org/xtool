import ArgumentParser
import Dependencies
import XUtils

/// A command that runs on its project's server.
package protocol ProjserverCommand: AsyncParsableCommand {
    var projserverOptions: ProjserverOptions { get }

    /// Dispatches the command by calling `operation`, with any dependencies that it should be dispatched with.
    ///
    /// The command runs on the server of the project in `d.workingDirectory`. Override this if the command
    /// finds out which project it's for in some other way.
    func withDispatchDependencies(_ operation: () async throws -> Void) async throws
}

extension ProjserverCommand {
    package func withDispatchDependencies(_ operation: () async throws -> Void) async throws {
        try await operation()
    }
}

package struct ProjserverOptions: ParsableArguments {
    @Flag(
        help: ArgumentHelp(
            "Run the command inline rather than spawning a project server",
            discussion: "Mutually exclusive with --projserver-restart",
        ),
    ) var projserverInline = false

    @Flag(
        help: ArgumentHelp(
            "Shut down any existing project server before running this command",
            discussion: "Mutually exclusive with --projserver-inline",
        )
    ) var projserverRestart = false

    package init() {}

    @OptionGroup var serverOptions: ProjserverServerOptions

    package func validate() throws {
        if projserverInline && projserverRestart {
            throw ValidationError("Cannot use --projserver-inline and --projserver-restart together")
        }
    }
}

package struct ProjserverServerOptions: ParsableArguments {
    package init() {}

    // TODO: path etc
}

extension ProjserverCommand {
    package func dispatch(arguments: [String]) async throws {
        try await withDispatchDependencies {
            if projserverOptions.projserverInline {
                // the environment that the command would see on a server
                BuildEnvironment(invokedWith: d.rawCommandEnvironment.variables()).apply()
                var command = self
                try await command.run()
            } else {
                try await ProjserverClient(options: projserverOptions.serverOptions)
                    .invokeCommand(arguments: arguments, restart: projserverOptions.projserverRestart)
            }
        }
    }
}
