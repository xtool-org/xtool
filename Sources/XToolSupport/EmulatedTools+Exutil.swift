import ArgumentParser
import Foundation
import XCLIUtils

/// Stands in for Xcode's `exutil`, which only ships with macOS.
///
/// Swift Build runs `exutil generate-appextension-plist` for ExtensionKit app
/// extensions and merges the plist it writes into the extension's Info.plist.
/// Apple's tool fills that fragment in from the extension point records on the
/// Mac, which aren't available here. The extension point is also declared in the
/// extension's own Info.plist (`EXAppExtensionAttributes` →
/// `EXExtensionPointIdentifier`, as in Xcode's templates), so an empty fragment
/// is enough for the build to go on and for the extension to work.
struct ExutilTool: EmulatedTool {
    var name: String { "exutil" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        do {
            try execute(commandLine: commandLine, workingDirectory: workingDirectory)
            return .result(status: .exit(0), stdout: Data(), stderr: Data())
        } catch {
            return .result(status: .exit(1), stdout: Data(), stderr: Data("exutil: \(error)\n".utf8))
        }
    }

    func execute(commandLine: [String], workingDirectory: String?) throws {
        guard commandLine.count >= 2, commandLine[1] == "generate-appextension-plist" else {
            throw Console.Error("Only `exutil generate-appextension-plist` is supported")
        }
        let options = try GenerateAppExtensionPlist.parse(Array(commandLine.dropFirst(2)))
        let directory = URL(
            fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath,
            isDirectory: true,
        )
        let output = URL(fileURLWithPath: options.output, relativeTo: directory)
        let empty = try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
        try empty.write(to: output)
    }

    private struct GenerateAppExtensionPlist: ParsableArguments {
        @Option var output: String
        // --module-name, --sdk-root, --bundle-identifier, the .swiftconstvalues files, ...
        @Argument(parsing: .allUnrecognized) var ignored: [String] = []
    }
}
