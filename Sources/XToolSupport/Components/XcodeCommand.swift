import Foundation
import ArgumentParser
import Dependencies
import XCLIUtils
import XUtils

struct XcodeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode",
        abstract: "Manage the copy of Xcode used by xtool on Linux",
        discussion: """
        Alternatively, you can set XTL_XCODE_APP=/path/to/Xcode.app
        """,
        subcommands: [
            XcodeInstallCommand.self,
            XcodeUninstallCommand.self,
            XcodeStatusCommand.self,
            XcodePrepareCommand.self,
        ],
    )

    static let macOSMessage = """
    The Xcode component is not used on macOS: xtool uses the Xcode selected \
    with `xcode-select` (or DEVELOPER_DIR).
    """
}

extension XcodeInstaller.Method: EnumerableFlag {
    static func help(for value: Self) -> ArgumentHelp? {
        switch value {
        case .copy: "Copy Xcode into xtool's data directory."
        case .symlink: "Symlink to Xcode.app instead of copying it. Requires a .app."
        case .hardlink: "Hardlink the contents of Xcode.app instead of copying them. Requires a .app."
        }
    }
}

struct XcodeInstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install Xcode for use by xtool",
    )

    @Argument(
        help: "Path to Xcode.xip or Xcode.app",
        completion: .file(extensions: ["xip", "app"])
    )
    var path: String

    @Flag var method: XcodeInstaller.Method = .copy

    @Flag(
        help: ArgumentHelp(
            "Only keep the parts of Xcode that xtool uses, saving disk space",
            discussion: """
            You'll need to reinstall Xcode when switching to a version of xtool that uses different parts of it.

            Incompatible with --symlink.
            """
        )
    )
    var slim = false

    @Flag(help: "Keep tvOS, watchOS and visionOS SDKs when slimming Xcode (also XTL_ALL_PLATFORMS=1).")
    var allPlatforms = false

    func run() async throws {
        try await InstallXcodeOperation(
            path: path,
            method: method,
            slim: slim,
            allPlatforms: allPlatforms,
        ).run()
    }
}

struct XcodeUninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Uninstall the Xcode component",
    )

    func run() async throws {
        #if os(macOS)
        d.out.print(XcodeCommand.macOSMessage)
        #else
        if try XcodeInstallation.uninstallComponent() {
            d.out.print("Uninstalled Xcode")
        } else {
            d.out.print("Xcode is not installed")
        }
        if try XcodeInstallation.fromEnvironment() != nil {
            d.out.print("""
            Note: \(XcodeInstallation.environmentVariable) is set, so xtool will \
            continue to use the Xcode it points to.
            """)
        }
        #endif
    }
}

struct XcodeStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the status of the selected Xcode",
    )

    func run() async throws {
        #if os(macOS)
        d.out.print(XcodeCommand.macOSMessage)
        #else
        guard let xcode = try XcodeInstallation.selected() else {
            d.out.print("Xcode status: not installed")
            return
        }
        d.out.print("Xcode status: installed")
        switch xcode.source {
        case .environment:
            d.out.print("Source: \(XcodeInstallation.environmentVariable)")
        case .component:
            let app = XcodeInstallation.componentApp
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: app.path) {
                d.out.print("Source: component (symlink to \(target))")
            } else {
                d.out.print("Source: component")
            }
        }
        d.out.print("Path: \(xcode.developerDirectory.path)")
        d.out.print("Version: \(xcode.version ?? "unknown")")
        if xcode.slimVersion != nil {
            d.out.print("Slim: yes")
        }
        if let sdks = try? XcodeInstaller.validate(developerDirectory: xcode.developerDirectory, quiet: true) {
            d.out.print("SDKs:")
            d.out.print(sdks.map { "- \($0)" }.joined(separator: "\n"))
        } else {
            d.out.print("warning: could not locate the iOS/macOS SDKs in this copy of Xcode.")
        }
        #endif
    }
}

struct XcodePrepareCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "prepare",
        abstract: "Prepare an Xcode.app bundle for later use by xtool",
        discussion: """
        Extracts the provided Xcode archive and/or slims down Xcode to just \
        the parts that xtool uses.

        The "prepared" Xcode app is written to <output>/Xcode.app. You can later \
        run `xtool xcode install` or point to it by setting \(XcodeInstallation.environmentVariable).

        You don't normally *need* this command (`xtool xcode install` handles the \
        preparation too) but it's useful if you want to prepare Xcode once and then \
        re-use it, such as on CI.

        EXAMPLES:

        Extract /in/Xcode.xip to /out/Xcode.app
          xtool xcode prepare /in/Xcode.xip /out

        Slim down an existing Xcode.app
          xtool xcode prepare --slim /in/Xcode.app /out
        """
    )

    @Argument(
        help: "Path to Xcode.xip, or Xcode.app with --slim",
        completion: .file(extensions: ["xip", "app"])
    )
    var input: String

    @Argument(
        help: "Directory to write Xcode.app into",
        completion: .directory
    )
    var output: String

    @Flag(help: "Only keep the parts of Xcode that xtool uses.")
    var slim = false

    @Flag(help: "Keep tvOS, watchOS and visionOS SDKs when slimming Xcode (also XTL_ALL_PLATFORMS=1).")
    var allPlatforms = false

    func run() async throws {
        let input = try XcodeInstaller.Input(path: input)
        let outputDir = URL(fileURLWithPath: (output as NSString).expandingTildeInPath, isDirectory: true)
            .standardizedFileURL
        let app = outputDir.appending(path: "Xcode.app", directoryHint: .isDirectory)
        if slim {
            try await XcodeInstaller(input: input, slim: true, allPlatforms: allPlatforms).export(to: app)
            d.out.print("Created a slim copy of Xcode at \(app.path)")
        } else {
            guard case .xip(let xip) = input else {
                throw Console.Error("'\(self.input)' is not an Xcode.xip. If you want to slim down an app bundle, use --slim.")
            }
            try await XcodeInstaller.extractXcode(fromXIP: xip, to: app)
            d.out.print("Extracted Xcode to \(app.path)")
        }
    }
}

// MARK: - Operations

struct InstallXcodeOperation {
    static let link = "http://developer.apple.com/download/all/?q=Xcode"

    var path: String
    var method: XcodeInstaller.Method = .copy
    var slim = false
    var allPlatforms = false

    func run() async throws {
        #if os(macOS)
        d.out.print("Skipping Xcode installation. \(XcodeCommand.macOSMessage)")
        #else
        // validate input before doing anything else
        let input = try XcodeInstaller.Input(path: path)
        try await XcodeInstaller(input: input, method: method, slim: slim, allPlatforms: allPlatforms).install()
        d.out.print("Installed Xcode")
        #endif
    }
}
