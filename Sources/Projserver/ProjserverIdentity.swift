import XCLIUtils
import XUtils
import Foundation
import Dependencies
import Subprocess

/// Captured at process startup so replacing the executable does not change a running server's identity.
struct ProjserverIdentity: Codable, Sendable, Equatable {
    var baseVersion: String
    var executable: ExecutableMetadata?
    /// The digest of the server's ``BuildEnvironment``.
    var buildEnvironment: String?
    /// The digest of the server's ``PersistentConfiguration``.
    var configuration: String?
    /// The `swift` in the `PATH` that the server was started with, which it uses for its whole lifetime.
    /// This is `nil` on macOS, where Swift comes from Xcode.
    var swift: String?

    init(baseVersion: String, buildEnvironment: String? = nil, configuration: String? = nil, swift: String? = nil) {
        self.baseVersion = baseVersion
        self.buildEnvironment = buildEnvironment
        self.configuration = configuration
        self.swift = swift
    }

    init(
        baseVersion: String,
        hasUncommittedChanges: Bool,
        executableURL: @autoclosure () -> URL,
        buildEnvironment: String? = nil,
        configuration: String? = nil,
        swift: String? = nil
    ) throws {
        self.init(
            baseVersion: baseVersion, buildEnvironment: buildEnvironment, configuration: configuration, swift: swift
        )
        // if this is a dev build, we also need executable metadata to detect changes.
        // if this is a known commit/version, we can just rely on the version info.
        executable = hasUncommittedChanges ? try ExecutableMetadata(url: executableURL()) : nil
    }

    static var executableURL: URL {
        (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]).absoluteURL).resolvingSymlinksInPath()
    }

    /// The identity of a server started by this process.
    static func current() async throws -> Self {
        @Dependency(\.projserverCommandRunner.version) var version
        @Dependency(\.rawCommandEnvironment) var environment
        let variables = environment.variables()
        return try await Self(
            baseVersion: version.version,
            hasUncommittedChanges: version.hasUncommittedChanges,
            executableURL: executableURL,
            buildEnvironment: BuildEnvironment(invokedWith: variables).digest,
            configuration: PersistentConfiguration(invokedWith: variables).digest,
            swift: currentSwift()
        )
    }

    private static func currentSwift() async -> String? {
        #if os(macOS)
        return nil
        #else
        // If Swift isn't installed, commands that need it will say so.
        guard let path = try? await Executable.name("swift").resolveInCommandPath() else { return nil }
        // the same Swift can be reachable via several directories, e.g. /bin and /usr/bin
        return URL(filePath: path.string).resolvingSymlinksInPath().path
        #endif
    }

    /// Why a server with this identity differs from one with the `expected` identity.
    enum Mismatch: Equatable, CustomStringConvertible {
        case version
        case buildEnvironment
        case configuration
        case swift

        var description: String {
            switch self {
            case .version: "xtool version changed"
            case .buildEnvironment: "build environment changed"
            case .configuration: "xtool settings changed"
            case .swift: "Swift toolchain changed"
            }
        }
    }

    /// How this identity differs from `expected`, or `nil` if it doesn't.
    func mismatch(expected: Self) -> Mismatch? {
        if self == expected { return nil }
        var sameEnvironment = self
        sameEnvironment.buildEnvironment = expected.buildEnvironment
        sameEnvironment.configuration = expected.configuration
        sameEnvironment.swift = expected.swift
        if sameEnvironment != expected { return .version }
        if buildEnvironment != expected.buildEnvironment { return .buildEnvironment }
        return configuration != expected.configuration ? .configuration : .swift
    }

    struct ExecutableMetadata: Codable, Sendable, Equatable {
        var device: UInt64
        var inode: UInt64
        var size: UInt64
        var modificationDate: Date

        init(url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            guard let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modificationDate = attributes[.modificationDate] as? Date else {
                throw Console.Error("Could not read executable metadata at \(url.path)")
            }
            self.device = device.uint64Value
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            self.modificationDate = modificationDate
        }
    }
}
