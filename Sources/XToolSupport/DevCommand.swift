import XCLIUtils
import XPIF
import Projserver
import Foundation
import ArgumentParser
import XKit
import Dependencies
import XUtils
import Subprocess

struct PackOperation {
    struct BuildOptions: ParsableArguments {
        @Option(
            name: .shortAndLong,
            help: "Build with configuration"
        ) var configuration: BuildConfiguration = .debug

        @Flag(
            name: .shortAndLong,
            help: "Verbose output"
        ) var verbose = false

        @Option(
            help: "Xcode scheme to build (overrides xtool.yml)"
        ) var scheme: String?

        @Flag(
            help: "Disable the sandbox when evaluating Swift Package manifests"
        )
        var disableSandbox = false

        @Option(
            help: "Directory for an Xcode project's package checkouts",
            completion: .directory
        ) var sourcePackagesPath: String?

        init() {}

        // this is load bearing: synthesized init doesn't work with ArgumentParser
        init(
            configuration: BuildConfiguration,
            verbose: Bool = false,
            scheme: String? = nil,
            disableSandbox: Bool = false,
            sourcePackagesPath: String? = nil,
        ) {
            self.configuration = configuration
            self.verbose = verbose
            self.scheme = scheme
            self.disableSandbox = disableSandbox
            self.sourcePackagesPath = sourcePackagesPath
        }

        var targets: BuildScope.Targets {
            scheme.map(BuildScope.Targets.scheme) ?? .automatic
        }
    }

    static let defaultTriple = "arm64-apple-ios"

    var triple: String?
    var buildOptions = BuildOptions(configuration: .debug)
    var hotReloadable = false

    var scope: BuildScope {
        BuildScope(
            targets: buildOptions.targets,
            configuration: buildOptions.configuration,
            triple: triple ?? Self.defaultTriple
        )
    }

    @discardableResult
    func run() async throws -> ProjectBuildResult {
        try await run { result, _ in result }
    }

    /// Builds the project, then invokes `body` while the configured build is still alive.
    func run<R>(
        _ body: (ProjectBuildResult, ConfiguredBuild) async throws -> R
    ) async throws -> R {
        let project = try await configure()
        let result = try await run(project) { $0 }
        return try await body(result, project.build)
    }

    /// Builds the project, then invokes `body` before any other build can replace the app.
    ///
    /// Use this to modify the app in place. Other builds of the project wait for `body`, so it shouldn't
    /// do anything open-ended, like running the app.
    func run<R: Sendable>(exclusively body: (ProjectBuildResult) async throws -> R) async throws -> R {
        try await run(configure(), exclusively: body)
    }

    private func configure() async throws -> (directory: URL, build: ConfiguredBuild) {
        let directory = d.workingDirectory
        let project = try await XToolProject.discover(start: directory)
        if case .swiftPM = project, buildOptions.sourcePackagesPath != nil {
            throw Console.Error("--source-packages-path requires an Xcode project or workspace.")
        }

        await project.tryEnsureLSPConfig()

        @Dependency(\.projectStore) var projectStore
        let model = try await projectStore.model(
            directory: directory,
            options: ProjectModel.Options(
                disableSandbox: buildOptions.disableSandbox,
                sourcePackagesDirectory: buildOptions.sourcePackagesPath.map {
                    URL(filePath: $0, directoryHint: .isDirectory, relativeTo: directory).absoluteURL
                }
            )
        )
        let build = try await model.configuredBuild(for: ConfiguredBuild.Parameters(hotReloadable: hotReloadable))
        return (model.directory, build)
    }

    private func run<R: Sendable>(
        _ project: (directory: URL, build: ConfiguredBuild),
        exclusively body: (ProjectBuildResult) async throws -> R
    ) async throws -> R {
        @Dependency(\.projectStore) var projectStore
        let (scope, verbose) = (scope, buildOptions.verbose)
        return try await projectStore.withExclusiveBuild(directory: project.directory) {
            let result = try await project.build.withScope(scope) { scoped in
                try await ProjectBuildOperation(build: scoped, verbose: verbose).run()
            }
            return try await body(result)
        }
    }
}

struct DevXcodeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "generate-xcode-project",
        abstract: "Generate Xcode project"
    )

    func run() async throws {
        let project = try await XToolProject.discover(start: d.workingDirectory)
        guard case .swiftPM(let swiftPM) = project else {
            throw Console.Error("generate-xcode-project requires a SwiftPM-based project")
        }

        let result = try await SwiftPMBuildDescriber(project: swiftPM).writeXcodeProject()

        d.out.print("Wrote to \(result.url.path)")
    }
}

struct DevBuildCommand: ProjserverCommand {
    static let configuration = CommandConfiguration(
        commandName: "build",
        abstract: "Build iOS app",
        discussion: """
        This command builds the Swift package or Xcode iOS app in the current directory
        """
    )

    @OptionGroup var packOptions: PackOperation.BuildOptions
    @OptionGroup var projserverOptions: ProjserverOptions

    @Flag(
        name: .shortAndLong,
        help: "Codesign the built app",
    ) var sign = false

    @Flag(
        name: .shortAndLong,
        help: "Output a .ipa file instead of a .app"
    ) var ipa = false

    @Option(
        help: ArgumentHelp(
            "Custom target triple to build for",
            discussion: "Defaults to '\(PackOperation.defaultTriple)'"
        )
    ) var triple: String?

    func run() async throws {
        let signingAuthToken: AuthToken?
        if sign {
            guard let token = try AuthToken.savedIfPresent() else {
                throw Console.Error("`build --sign` requires logging in with `xtool auth`")
            }
            signingAuthToken = token
        } else {
            signingAuthToken = nil
        }

        let url = try await PackOperation(
            triple: triple,
            buildOptions: packOptions
        ).run(exclusively: { result in
            if let signingAuthToken { try await signApp(at: result.url, token: signingAuthToken) }
            return ipa ? try await packageApp(at: result.url) : result.url
        })

        d.out.print("Wrote to \(url.path)")
    }

    private func signApp(at url: URL, token: AuthToken) async throws {
        let installDelegate = XToolInstallerDelegate()
        let installer = IntegratedInstaller(
            auth: token.authData(),
            delegate: installDelegate
        )
        do {
            defer {
                await installDelegate.finish()
                d.out.print()
            }
            try await installer.signInPlace(app: url)
        } catch let error as CancellationError {
            throw error
        } catch {
            d.out.print("Error: \(error)")
            throw ExitCode.failure
        }
    }

    /// Moves the app into an `.ipa` next to it, and returns that.
    private func packageApp(at url: URL) async throws -> URL {
        @Dependency(\.zipCompressor) var compressor
        let output = url.deletingPathExtension().appendingPathExtension("ipa")
        let tmpDir = try TemporaryDirectory(name: "Payload")
        let payloadDir = tmpDir.url
        try FileManager.default.moveItem(at: url, to: payloadDir.appendingPathComponent(url.lastPathComponent))
        let ipaURL = try await compressor.compress(directory: payloadDir) { progress in
            if let progress {
                let percent = Int(progress * 100)
                d.out.print("\rPackaging... \(percent)%", terminator: "")
            } else {
                d.out.print("\rPackaging...", terminator: "")
            }
        }
        d.out.print()
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: ipaURL, to: output)
        return output
    }
}

struct DevRunCommand: ProjserverCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Build and run iOS app",
        discussion: """
        This command deploys the Swift package or Xcode iOS app in the current directory
        """
    )

    @OptionGroup var packOptions: PackOperation.BuildOptions
    @OptionGroup var projserverOptions: ProjserverOptions

    @Flag(
        name: [.customShort("s"), .customLong("simulator")],
        help: "Target the iOS Simulator (macOS only)",
    ) var explicitSimulator = false

    @Flag(
        inversion: .prefixedEnableDisable,
        help: "Attach console when running on the simulator (default: true)",
    ) var console: Bool?

    @Flag(
        name: .shortAndLong,
        help: "Hot reload Swift files as they're edited (implies --simulator)",
    ) var watch = false

    var simulator: Bool {
        explicitSimulator || watch
    }

    @Option(help: .hidden) var xloadPath: String?

    #if os(macOS)
    var triple: String? {
        if simulator {
            #if arch(arm64)
            return "arm64-apple-ios-simulator"
            #elseif arch(x86_64)
            return "x86_64-apple-ios-simulator"
            #else
            #error("Unsupported architecture")
            #endif
        }
        return nil
    }
    #else
    var triple: String? { nil }
    #endif

    @OptionGroup var connectionOptions: ConnectionOptions

    func run() async throws {
        let operation = PackOperation(
            triple: triple,
            buildOptions: packOptions,
            hotReloadable: watch,
        )

        #if os(macOS)
        if simulator {
            if watch {
                // keep the configured build alive: the hot reloader uses it to get compiler args
                try await operation.run { output, build in
                    let hotReloader = try await HotReloader(
                        build: build, scope: operation.scope, xloadPath: xloadPath
                    )
                    try await SimInstallOperation(
                        path: output.url,
                        bundleID: output.bundleID,
                        console: console != false,
                        hotReloader: hotReloader,
                    ).run()
                }
            } else {
                let output = try await operation.run()
                try await SimInstallOperation(
                    path: output.url,
                    bundleID: output.bundleID,
                    console: console != false,
                ).run()
            }
            return
        }
        #endif

        let output = try await operation.run()

        let token = try AuthToken.saved()

        let client = try await connectionOptions.client()
        d.out.print("Installing to device: \(client.deviceName) (udid: \(client.udid))")

        let installDelegate = XToolInstallerDelegate()
        let installer = IntegratedInstaller(
            auth: token.authData(),
            delegate: installDelegate
        )

        defer {
            await installDelegate.finish()
            d.out.print()
        }

        do {
            try await installer.install(
                app: output.url,
                udid: client.udid,
                lookupMode: .only(client.connectionType),
                configureDevice: false,
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            d.out.print("\nError: \(error)")
            throw ExitCode.failure
        }
    }

    func validate() throws {
        #if !os(macOS)
        guard !simulator else {
            throw ValidationError("`--simulator` is only supported on macOS")
        }
        #endif

        if console == true && !simulator {
            throw ValidationError("`--enable-console` is only supported when targeting the simulator")
        }

        if watch && packOptions.configuration != .debug {
            throw ValidationError("`--watch` is only supported with the debug configuration")
        }

        if xloadPath != nil && !watch {
            throw ValidationError("`--xload-path` requires `--watch`")
        }
    }
}

struct DevCleanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clean",
        abstract: "Delete the project's build cache",
        discussion: """
        This also shuts down the project server, which cancels any commands that are using it.

        Finished products in ./xtool are left alone.

        Projects share some caches, like compiled SDK modules. Use --all to delete those too, along with \
        every other project's caches.
        """
    )

    @Flag(help: "Delete every project's individual caches, alongside shared caches") var all = false

    func run() async throws {
        let directory = d.workingDirectory
        // servers keep their projects loaded, and rely on their build output
        let serverOptions = ProjserverServerOptions()
        if all {
            try await ProjserverClient.shutdownAll(options: serverOptions)
        } else {
            try await ProjserverClient(options: serverOptions).shutdown()
        }
        let removedLegacyOutput = ProjectLayout(project: directory).removeLegacyBuildOutput()
        let removedOutput = try all ? SharedCache.cleanAll() : ProjectCache(project: directory).clean()
        guard removedOutput || removedLegacyOutput else {
            d.out.print("Nothing to clean")
            return
        }
        d.out.print(all ? "Cleaned all caches" : "Cleaned project cache")
    }
}

struct DevCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dev",
        abstract: "Build and run a Swift package or Xcode project",
        subcommands: [
            DevXcodeCommand.self,
            DevBuildCommand.self,
            DevRunCommand.self,
            DevCleanCommand.self,
            DevBSPCommand.self,
        ],
        defaultSubcommand: DevRunCommand.self
    )
}

extension BuildConfiguration: ExpressibleByArgument {}

#if os(macOS)
import Subprocess

struct SimInstallOperation {
    var path: URL
    var bundleID: String
    var console: Bool
    var hotReloader: HotReloader?

    // TODO: allow customizing this
    var simulator = "booted"

    /// Variables to add to the environment of `simctl launch`.
    var launchEnvironment: [Environment.Key: String] {
        // simctl passes these on to the app. They aren't build settings, so they have to come from
        // the client: the project server's own environment doesn't include them.
        let forwarded = d.rawCommandEnvironment.variables()
            .filter { $0.key.hasPrefix("SIMCTL_CHILD_") }
            .map { (Environment.Key(stringLiteral: $0.key), $0.value) }
        return Dictionary(uniqueKeysWithValues: forwarded)
            .merging(hotReloader?.launchEnvironment ?? [:]) { _, hotReloading in hotReloading }
    }

    func run() async throws {
        let simctlRaw = try await Subprocess.run(
            .path("/usr/bin/xcrun"),
            arguments: ["-f", "simctl"],
            output: .string(limit: .max)
        ).checkSuccess().standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let simctl = FilePath(simctlRaw)

        try await Subprocess.run(
            .path(simctl),
            arguments: ["install", simulator, path.path],
            output: .discarded
        )
        .checkSuccess()

        d.out.print("Installed to simulator")

        var launchFlags: [String] = [
            "--terminate-running-process",
        ]
        if console {
            launchFlags.append("--console-pty")
        }

        try await withThrowingDiscardingTaskGroup { group in
            if let hotReloader {
                group.addTask { try await hotReloader.watch() }
            }

            try await withXToolOutput { output, error in
                try await Subprocess.run(
                    .path(simctl),
                    arguments: Arguments(["launch"] + launchFlags + [simulator, bundleID]),
                    environment: .inherit.updating(launchEnvironment),
                    platformOptions: .withGracefulShutDown,
                    output: output,
                    error: error,
                )
                .checkSuccess()
            }

            // With the console attached, `launch` returns once the app exits, so we're done.
            // Otherwise it returns immediately, so keep watching until we're interrupted.
            if console { group.cancelAll() }
        }
    }
}
#endif
