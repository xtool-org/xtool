import ArgumentParser
import XCLIUtils

struct SDKCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sdk",
        abstract: "No longer supported: use `xtool xcode` instead",
        shouldDisplay: false,
    )

    @Argument(parsing: .captureForPassthrough)
    var arguments: [String] = []

    func run() async throws {
        throw Console.Error("""
        'xtool sdk' is no longer supported. Use 'xtool xcode' instead.
        """)
    }
}
