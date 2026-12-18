import ArgumentParser
import Foundation
import XCLIUtils

/// Implements the parts of Xcode's `xcstringstool` that SwiftBuild invokes:
///
/// - `xcstringstool compile [--dry-run] [-l <lang>...] [--force-build-all-strings] --output-directory <dir> <file>`
/// - `xcstringstool generate-symbols --language swift --output-directory <dir> <file>`
package struct XCStringsTool: EmulatedTool {
    package var name: String { "xcstringstool" }

    package init() {}

    package func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        let directory = URL(
            fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath,
            isDirectory: true,
        )
        var output = Output()
        let status: Int32
        do {
            status = try run(arguments: Array(commandLine.dropFirst()), in: directory, output: &output)
        } catch let error as Failure {
            output.writeError(error.message)
            status = 1
        } catch {
            output.writeError("Error: \(Command.fullMessage(for: error))")
            status = Command.exitCode(for: error).rawValue
        }
        return .result(status: .exit(status), stdout: Data(output.stdout.utf8), stderr: Data(output.stderr.utf8))
    }

    private struct Output {
        var stdout = ""
        var stderr = ""

        mutating func writeLine(_ line: String) {
            stdout += line + "\n"
        }

        mutating func writeError(_ line: String) {
            stderr += line + "\n"
        }
    }

    private struct Failure: Error {
        var message: String
    }

    private func run(arguments: [String], in directory: URL, output: inout Output) throws -> Int32 {
        guard let subcommand = arguments.first else {
            throw Failure(message: "Error: Missing subcommand. Supported subcommands: compile, generate-symbols")
        }
        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "compile":
            return try compile(Compile.parse(rest), in: directory, output: &output)
        case "generate-symbols":
            return try generateSymbols(GenerateSymbols.parse(rest), in: directory, output: &output)
        default:
            throw Failure(message: "Error: Unsupported subcommand '\(subcommand)'")
        }
    }

    private func compile(_ options: Compile, in directory: URL, output: inout Output) throws -> Int32 {
        guard options.format == "stringsAndStringsdict" else {
            throw Failure(message: "Error: Unsupported format '\(options.format)'")
        }
        guard options.serializationFormat == "text" else {
            throw Failure(message: "Error: Unsupported serialization format '\(options.serializationFormat)'")
        }

        // Don't standardize these: on Darwin that strips /private, so dry run output
        // paths wouldn't match the ones SwiftBuild passed in.
        let input = URL(fileURLWithPath: options.inputFile, relativeTo: directory).absoluteURL
        let outputDirectory = URL(fileURLWithPath: options.outputDirectory, relativeTo: directory).absoluteURL
        let catalog = try loadCatalog(at: input)
        let result = StringCatalogCompiler(
            catalog: catalog,
            tableName: input.deletingPathExtension().lastPathComponent,
            languages: options.language.isEmpty ? nil : Set(options.language),
            forceBuildAllStrings: options.forceBuildAllStrings
        ).compile()
        let files = result.files.sorted { $0.key < $1.key }

        if options.dryRun {
            // Like xcstringstool, report outputs without validating the strings, so
            // that errors are surfaced by the compile task itself.
            for (path, _) in files {
                output.writeLine(outputDirectory.appendingPathComponent(path).path)
            }
            return 0
        }

        guard result.diagnostics.isEmpty else {
            for diagnostic in result.diagnostics {
                output.writeError(diagnostic.formatted(path: input.path))
            }
            return 1
        }

        for (path, contents) in files {
            let url = outputDirectory.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.xmlData().write(to: url, options: .atomic)
        }
        return 0
    }

    private func generateSymbols(_ options: GenerateSymbols, in directory: URL, output: inout Output) throws -> Int32 {
        for language in options.language where language != "swift" {
            throw Failure(message: "Error: Generating symbols for '\(language)' is not supported")
        }

        let input = URL(fileURLWithPath: options.inputFile, relativeTo: directory).absoluteURL
        let outputDirectory = URL(fileURLWithPath: options.outputDirectory, relativeTo: directory).absoluteURL
        let catalog = try loadCatalog(at: input)
        let tableName = input.deletingPathExtension().lastPathComponent
        let result = StringSymbolGenerator(catalog: catalog, tableName: tableName).generate()

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let file = outputDirectory.appendingPathComponent("GeneratedStringSymbols_\(tableName).swift")
        try Data(result.source.utf8).write(to: file, options: .atomic)

        for diagnostic in result.diagnostics {
            output.writeError(diagnostic.formatted(path: input.path))
        }
        return result.diagnostics.isEmpty ? 0 : 1
    }

    private func loadCatalog(at url: URL) throws -> StringCatalog {
        do {
            return try StringCatalog(contentsOf: url)
        } catch let diagnostic as StringCatalogDiagnostic {
            throw Failure(message: diagnostic.formatted(path: url.path))
        } catch {
            throw Failure(message: StringCatalogDiagnostic(error.localizedDescription).formatted(path: url.path))
        }
    }

    private struct Command: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "xcstringstool")
    }

    private struct Compile: ParsableArguments {
        @Argument var inputFile: String
        @Option(name: [.customShort("o"), .long]) var outputDirectory: String
        @Option(name: [.customShort("f"), .long]) var format = "stringsAndStringsdict"
        @Option(name: [.customShort("l"), .long]) var language: [String] = []
        @Option var serializationFormat = "text"
        @Flag var forceBuildAllStrings = false
        @Flag var dryRun = false
    }

    private struct GenerateSymbols: ParsableArguments {
        @Argument var inputFile: String
        @Option(name: [.customShort("o"), .long]) var outputDirectory: String
        @Option(name: [.customShort("l"), .long]) var language: [String]
    }
}
