#if !os(macOS)
import AssetKit
import Foundation
import XCLIUtils
import XUtils

/// Compiles asset catalogs with AssetKit in place of Xcode's `actool`.
struct AssetCatalogTool: EmulatedTool {
    var name: String { "actool" }

    func execute(commandLine: [String]) async throws -> EmulatedToolResult {
        let directory = d.workingDirectory
        // Like actool, ACTool reports everything (including errors) on stdout.
        do {
            let tool = try ACTool(arguments: Array(commandLine.dropFirst()))
            let stdout = try await tool.run(workingDirectory: directory)
            return .result(status: .exit(0), stdout: stdout, stderr: Data())
        } catch {
            return .result(status: .exit(error.exitCode), stdout: error.output, stderr: Data())
        }
    }
}

#endif
