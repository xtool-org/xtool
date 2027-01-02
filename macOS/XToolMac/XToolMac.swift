import Foundation
import Dependencies
import XToolSupport
import XKit

@main enum XToolMacMain {
    static func main() async throws {
        // the bin/xtool script invokes us with this env var, allowing us to
        // detect command-line invocations vs a UI app launch
        if isCLIInvocation(
            environment: ProcessInfo.processInfo.environment,
            arguments: CommandLine.arguments
        ) {
            try await runXTool()
        } else {
            XToolMacUI.main()
        }
    }

    static func isCLIInvocation(environment: [String: String], arguments: [String]) -> Bool {
        if environment["XTL_CLI"] == "1" { return true }
        let args = Array(arguments.dropFirst())
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg.hasPrefix("-psn_") {
                index += 1
                continue
            }
            if arg == "-NSDocumentRevisionsDebugMode" {
                index += 2
                continue
            }
            return true
        }
        return false
    }

    private static func runXTool() async throws {
        try await withDependencies {
            $0.keyValueStorage = KeychainStorage(service: "sh.xtool.keychain.credentials")
        } operation: {
            try await XTool.run()
        }
    }
}
