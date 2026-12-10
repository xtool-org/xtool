import ArgumentParser
import Foundation
import XUtils

struct XCStringsTool: EmulatedTool {
    var name: String { "xcstringstool" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        var inputPathForDiagnostics: String?
        do {
            return try run(
                commandLine: commandLine,
                workingDirectory: workingDirectory,
                inputPathForDiagnostics: &inputPathForDiagnostics
            )
        } catch {
            let prefix = inputPathForDiagnostics.map { "\($0): " } ?? "xcstringstool: "
            let message = "\(prefix)error: \(error)\n"
            return .result(status: .exit(1), stdout: Data(), stderr: Data(message.utf8))
        }
    }

    private func run(
        commandLine: [String],
        workingDirectory: String?,
        inputPathForDiagnostics: inout String?
    ) throws -> EmulatedToolResult {
        let baseDirectory = resolveDirectoryURL(
            workingDirectory ?? FileManager.default.currentDirectoryPath
        )

        switch try parseInvocation(commandLine: commandLine) {
        case .help(let text):
            let output = text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
            return .result(status: .exit(0), stdout: Data(output.utf8), stderr: Data())
        case .compile(let options):
            return try runCompile(
                options,
                relativeTo: baseDirectory,
                inputPathForDiagnostics: &inputPathForDiagnostics
            )
        case .generateSymbols(let options):
            return try runGenerateSymbols(
                options,
                relativeTo: baseDirectory,
                inputPathForDiagnostics: &inputPathForDiagnostics
            )
        }
    }

    private func parseInvocation(commandLine: [String]) throws -> Invocation {
        let args = Array(commandLine.dropFirst())
        guard let subcommand = args.first else {
            throw Console.Error("Missing xcstringstool subcommand (expected 'compile' or 'generate-symbols')")
        }
        if subcommand == "-h" || subcommand == "--help" {
            return .help("OVERVIEW: Emulated xcstringstool supporting 'compile' and 'generate-symbols'.")
        }

        let remaining = Array(args.dropFirst())
        switch subcommand {
        case "compile":
            return try parseSubcommand(CompileOptions.self, arguments: remaining) { .compile($0) }
        case "generate-symbols":
            return try parseSubcommand(GenerateSymbolsOptions.self, arguments: remaining) {
                .generateSymbols($0)
            }
        default:
            throw Console.Error("Unsupported xcstringstool subcommand '\(subcommand)'")
        }
    }

    private func parseSubcommand<Options: ParsableArguments>(
        _ type: Options.Type,
        arguments: [String],
        build: (Options) -> Invocation
    ) throws -> Invocation {
        do {
            return build(try type.parse(arguments))
        } catch {
            if type.exitCode(for: error) == .success {
                return .help(type.message(for: error))
            }
            let description = type.message(for: error)
            throw Console.Error(description.isEmpty ? "\(error)" : description)
        }
    }

    private func runCompile(
        _ options: CompileOptions,
        relativeTo baseDirectory: URL,
        inputPathForDiagnostics: inout String?
    ) throws -> EmulatedToolResult {
        let inputURL = resolveURL(options.input, relativeTo: baseDirectory, isDirectory: false)
        inputPathForDiagnostics = inputURL.path
        let outputDirectoryURL = resolveURL(
            options.outputDirectory,
            relativeTo: baseDirectory,
            isDirectory: true
        )

        if let format = options.format, format != "stringsAndStringsdict" {
            throw Console.Error("Unsupported --format '\(format)' (only 'stringsAndStringsdict' is supported)")
        }
        if let serializationFormat = options.serializationFormat,
           !["text", "xml"].contains(serializationFormat) {
            throw Console.Error("Unsupported --serialization-format '\(serializationFormat)'")
        }

        let tableName = inputURL.deletingPathExtension().lastPathComponent
        let catalogData = try Data(contentsOf: inputURL)
        let catalog = try StringCatalogCompiler.decode(catalogData)
        let result = try StringCatalogCompiler.compile(
            catalog,
            tableName: tableName,
            languages: options.languages,
            forceBuildAllStrings: options.forceBuildAllStrings
        )

        let resolvedOutputs = try result.outputs.map { output in
            let destination = try Self.resolveContainedOutputURL(
                relativePath: output.relativePath,
                inside: outputDirectoryURL
            )
            return (destination: destination, data: output.data)
        }

        let stderrText = result.warnings.map { "\(inputURL.path): warning: \($0)\n" }.joined()
        if options.dryRun {
            let stdoutText = resolvedOutputs.isEmpty
                ? ""
                : resolvedOutputs.map(\.destination.path).joined(separator: "\n") + "\n"
            return .result(
                status: .exit(0),
                stdout: Data(stdoutText.utf8),
                stderr: Data(stderrText.utf8)
            )
        }

        for entry in resolvedOutputs {
            try FileManager.default.createDirectory(
                at: entry.destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try entry.data.write(to: entry.destination, options: .atomic)
        }

        return .result(status: .exit(0), stdout: Data(), stderr: Data(stderrText.utf8))
    }

    private func runGenerateSymbols(
        _ options: GenerateSymbolsOptions,
        relativeTo baseDirectory: URL,
        inputPathForDiagnostics: inout String?
    ) throws -> EmulatedToolResult {
        let inputURL = resolveURL(options.input, relativeTo: baseDirectory, isDirectory: false)
        inputPathForDiagnostics = inputURL.path
        let outputDirectoryURL = resolveURL(
            options.outputDirectory,
            relativeTo: baseDirectory,
            isDirectory: true
        )

        guard options.language == "swift" else {
            throw Console.Error(
                "Unsupported --language '\(options.language)' (only 'swift' is supported)"
            )
        }

        let tableName = inputURL.deletingPathExtension().lastPathComponent
        try StringCatalogCompiler.validatePathComponent(tableName, kind: "table name")

        let outputFile = try Self.resolveContainedOutputURL(
            relativePath: "GeneratedStringSymbols_\(tableName).swift",
            inside: outputDirectoryURL
        )

        let catalogData = try Data(contentsOf: inputURL)
        let catalog = try StringCatalogCompiler.decode(catalogData)

        var stderrText = ""
        if catalog.strings.values.contains(where: { $0.extractionState == "manual" }) {
            stderrText = "\(inputURL.path): warning: xcstringstool generate-symbols emits a stub on "
                + "Linux; keys marked 'manual' do not generate Swift string symbols\n"
        }

        let stub = "// Generated by xtool xcstringstool emulation (generate-symbols stub)\n"
        try FileManager.default.createDirectory(
            at: outputFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(stub.utf8).write(to: outputFile, options: .atomic)

        return .result(status: .exit(0), stdout: Data(), stderr: Data(stderrText.utf8))
    }

    private func resolveDirectoryURL(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    private func resolveURL(_ path: String, relativeTo base: URL, isDirectory: Bool) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: isDirectory).standardizedFileURL
        }
        return URL(fileURLWithPath: path, isDirectory: isDirectory, relativeTo: base).standardizedFileURL
    }

    static func resolveContainedOutputURL(relativePath: String, inside outputDirectory: URL) throws -> URL {
        let components = relativePath.split(separator: "/")
        guard !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"),
              !components.contains(".."),
              !components.contains(".")
        else {
            throw Console.Error("Output path '\(relativePath)' escapes output directory '\(outputDirectory.path)'")
        }

        let base = outputDirectory.standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        let resolved = URL(fileURLWithPath: relativePath, isDirectory: false, relativeTo: base)
            .standardizedFileURL
        guard resolved.path.hasPrefix(basePrefix) else {
            throw Console.Error("Output path '\(relativePath)' escapes output directory '\(base.path)'")
        }
        return resolved
    }

    private enum Invocation {
        case help(String)
        case compile(CompileOptions)
        case generateSymbols(GenerateSymbolsOptions)
    }

    private struct CompileOptions: ParsableArguments {
        @Flag(name: .long) var dryRun = false
        @Option(name: [.customShort("l"), .customLong("language")]) var languages: [String] = []
        @Flag(name: .long) var forceBuildAllStrings = false
        @Option(name: .long) var format: String?
        @Option(name: .long) var serializationFormat: String?
        @Option(name: [.customShort("o"), .long]) var outputDirectory: String
        @Argument var input: String
    }

    private struct GenerateSymbolsOptions: ParsableArguments {
        @Option(name: [.customShort("l"), .long]) var language: String
        @Option(name: [.customShort("o"), .long]) var outputDirectory: String
        @Argument var input: String
    }
}
