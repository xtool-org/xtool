import ArgumentParser
import Foundation
import XCLIUtils
import XKit
import XUtils

struct SetupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Set up xtool for iOS development",
        discussion: """
        Authenticates with Apple if needed, then installs any missing components.

        On Linux, this is equivalent to running `xtool auth && xtool xcode install`. \
        If XTL_XCODE_APP is set to the path of an Xcode.app, that Xcode is used instead of installing one.
        """
    )

    func run() async throws {
        try await SetupOperation().run()
    }
}

struct SetupOperation {
    var quiet = false

    func run() async throws {
        try await AuthOperation(logoutFromExisting: false, quiet: quiet).run()

        #if !os(macOS)
        if let xcode = try XcodeInstallation.selected() {
            if !quiet {
                switch xcode.source {
                case .environment:
                    d.out.print("Using Xcode from \(XcodeInstallation.environmentVariable): \(xcode.app.path)")
                case .component:
                    d.out.print("Xcode is installed.")
                }
            }
            return
        }

        let path = try await Console.prompt("""
        Now installing Xcode.

        Please download Xcode from \(InstallXcodeOperation.link)
        and enter the path to the downloaded Xcode.xip.

        Path to Xcode.xip: \("" /* pacify swiftlint trailing_whitespace */)
        """)

        try await InstallXcodeOperation(path: path).run()
        #endif
    }
}
