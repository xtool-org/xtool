import XUtils
import Dependencies
import Foundation
import Subprocess

public struct Toolchain: Sendable {
    public var toolchainRoot: FilePath
    public var swiftTool: FilePath
    public var swiftVersion: SwiftVersion
    public var runtimeResourcePath: FilePath
    /// The compiler's default target triple, i.e. the host.
    public var hostTriple: String
    /// The JSON output of `swift -print-target-info`.
    public var targetInfo: Data
}

public struct ToolchainProvider: DependencyKey, Sendable {
    public var toolchain: @Sendable () async throws -> Toolchain

    public init(toolchain: @escaping @Sendable () async throws -> Toolchain) {
        self.toolchain = toolchain
    }

    public static var liveValue: Self {
        Self { try await liveToolchain.value }
    }

    public static var testValue: Self {
        // allow tests to use the live Swift toolchain by default
        liveValue
    }

    fileprivate static let liveToolchain = Task<Toolchain, Error> {
        #if os(macOS)
        let swiftTool = FilePath(
            try await Subprocess.run(
                .path("/usr/bin/xcrun"),
                arguments: ["-f", "swift"],
                output: .string(limit: .max)
            )
            .checkSuccess()
            .standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
        )
        #else
        // not the build environment's PATH: Swift is often installed elsewhere (e.g. by swiftly)
        let swiftTool = try await Executable.name("swift").resolveInCommandPath()
        #endif

        struct SwiftTargetInfo: Decodable {
            var compilerVersion: String
            struct Target: Decodable {
                var triple: String
            }
            var target: Target
            struct Paths: Decodable {
                var runtimeResourcePath: String
            }
            var paths: Paths
        }
        let targetInfoData: Data
        let targetInfo: SwiftTargetInfo
        do {
            targetInfoData = try await Subprocess.run(
                .path(swiftTool),
                arguments: ["-print-target-info"],
                output: .data(limit: .max)
            ).checkSuccess().standardOutput
            targetInfo = try JSONDecoder().decode(SwiftTargetInfo.self, from: targetInfoData)
        } catch {
            throw Console.Error("Failed to query Swift compiler info: \(error)")
        }

        let runtimeResourcePath = targetInfo.paths.runtimeResourcePath
        let swiftVersion = try SwiftVersion(targetInfo.compilerVersion).orThrow(
            Console.Error("Could not parse Swift version: '\(targetInfo.compilerVersion)'")
        )

        let trimmed: Substring
        if runtimeResourcePath.hasSuffix("/usr/lib/swift") {
            trimmed = runtimeResourcePath.dropLast("/usr/lib/swift".count)
        } else if runtimeResourcePath.hasSuffix("/usr/local/lib/swift") {
            trimmed = runtimeResourcePath.dropLast("/usr/local/lib/swift".count)
        } else if runtimeResourcePath.hasSuffix("/lib/swift") {
            trimmed = runtimeResourcePath.dropLast("/lib/swift".count)
        } else {
            throw Console.Error("Unexpected toolchain resource path: \(runtimeResourcePath)")
        }
        let toolchainRoot = FilePath(trimmed.isEmpty ? "/" : String(trimmed))
        Signposter.track("Resolved toolchain")

        return Toolchain(
            toolchainRoot: toolchainRoot,
            swiftTool: swiftTool,
            swiftVersion: swiftVersion,
            runtimeResourcePath: FilePath(runtimeResourcePath),
            hostTriple: targetInfo.target.triple,
            targetInfo: targetInfoData,
        )
    }
}

extension DependencyValues {
    public var toolchainProvider: ToolchainProvider {
        get { self[ToolchainProvider.self] }
        set { self[ToolchainProvider.self] = newValue }
    }

    public var toolchain: Toolchain {
        get async throws {
            try await toolchainProvider.toolchain()
        }
    }
}
