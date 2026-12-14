import Dependencies
import Foundation
import Subprocess
import XUtils

// MARK: - Tools

extension EmulatedTools: DependencyKey {
    static let liveValue = EmulatedTools({
        var tools: [any EmulatedTool] = [
            SwiftCompilerTool(),
            MetalTool(),
        ]
        #if !os(macOS)
        tools += [
            LSRegisterTool(),
            EmbeddedBinaryValidationTool(),
            ObjcopyTool(mode: .strip),
            ObjcopyTool(mode: .bitcodeStrip),
            ChmodTool(),
            CodesignTool(),
            DerqTool(),
        ]
        #endif
        return tools
    }())
}

private struct LSRegisterTool: EmulatedTool {
    var name: String { "lsregister" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}

private struct EmbeddedBinaryValidationTool: EmulatedTool {
    var name: String { "embeddedBinaryValidationUtility" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}

struct ObjcopyTool: EmulatedTool {
    enum Mode {
        case strip
        case bitcodeStrip

        var name: String {
            switch self {
            case .strip: "strip"
            case .bitcodeStrip: "bitcode_strip"
            }
        }
    }

    let mode: Mode
    var name: String { mode.name }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        var remaining = commandLine.dropFirst().filter { $0 != "-no_atom_info" }
        // Swift Build strips app extensions with `-x -T`. Without --strip-all, llvm-objcopy
        // (before llvm/llvm-project#228607) lets -T remove imported Swift symbols that the
        // indirect symbol table still points at, and the next strip of the binary crashes.
        // -T makes llvm-objcopy strip everything it can, so ask for that explicitly.
        if mode == .strip, remaining.contains("-T"), let index = remaining.firstIndex(of: "-x") {
            remaining[index] = "-s"
        }
        return try await Subprocess.run(
            .name("llvm-objcopy"),
            arguments: Arguments(
                executablePathOverride: name,
                remainingValues: remaining,
            ),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

private struct ChmodTool: EmulatedTool {
    var name: String { "chmod" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        var remaining = Array(commandLine.dropFirst())
        // SetAttributesSpec conditions the -H flag on whether the target is Darwin, rather
        // than whether the host is Darwin
        if let index = remaining.firstIndex(of: "-RH") {
            remaining[index] = "-R"
        }
        return try await Subprocess.run(
            .name("chmod"),
            arguments: Arguments(remaining),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

private struct MetalTool: EmulatedTool {
    var name: String { "metal" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        try await Subprocess.run(
            MetalToolchainManager.shared.metalCommand(
                Array(commandLine.dropFirst()),
                environment: Environment(environment),
                workingDirectory: workingDirectory.map { FilePath($0) },
            ),
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

extension Environment {
    init(_ dictionary: [String: String]) {
        self = .custom([]).updating(
            Dictionary(uniqueKeysWithValues: dictionary.map {
                (Environment.Key(stringLiteral: $0.key), $0.value)
            })
        )
    }
}

extension ExecutionResult where Output == DataOutput, Error == DataOutput {
    var emulatedToolResult: EmulatedToolResult {
        .result(
            status: terminationStatus.emulatedToolExitStatus,
            stdout: standardOutput,
            stderr: standardError
        )
    }
}

extension TerminationStatus {
    var emulatedToolExitStatus: EmulatedToolExitStatus {
        switch self {
        case .exited(let code): .exit(numericCast(code))
        case .signaled(let signal): .uncaughtSignal(numericCast(signal))
        }
    }
}
