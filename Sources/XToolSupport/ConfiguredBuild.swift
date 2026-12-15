import Dependencies
import Foundation
import SwiftBuild
import XUtils

/// A project configured for building with a particular set of ``Parameters``.
///
/// This is the configure-time half of a build, akin to a CMake build tree: it's set up once,
/// and then any number of operations run against it, each with its own ``BuildScope``
/// (see ``withScope(_:_:)``). Each configured build has its own Swift Build session.
actor ConfiguredBuild {
    /// The configure-time choices that distinguish one ``ConfiguredBuild`` of a project from another.
    ///
    /// Each set of parameters gets its own configured build, and so its own Swift Build session.
    /// Choices that can vary between operations on the same configured build belong in
    /// ``BuildScope`` instead.
    struct Parameters: Hashable, Sendable {
        enum Arena: Hashable, Sendable {
            /// Regular builds.
            case build
            /// Index preparation for the build server.
            case index
        }

        /// Whether the build supports hot reloading.
        ///
        /// Hot reloadable builds use XOJIT previews to compute per-file compile commands,
        /// and link with interposable symbols.
        var hotReloadable = false
        var arena = Arena.build
    }

    nonisolated let parameters: Parameters
    nonisolated let swiftBuildSession: SwiftBuildSession
    /// The build service's info for the host triple.
    nonisolated let hostInfo: SWBBuildTargetInfo
    nonisolated let projectDirectory: URL
    /// The host toolchain's runtime resource directory.
    nonisolated let runtimeResourcePath: FilePath
    /// The snapshot whose PIF is loaded into the session.
    nonisolated let snapshot: ProjectSnapshot
    /// The build service's info for each triple that's been built for.
    private var targetInfos: [String: SWBBuildTargetInfo] = [:]

    init(snapshot: ProjectSnapshot, parameters: Parameters) async throws {
        Signposter.track("Creating build session")
        let swiftBuildSession = try await SwiftBuildSession()
        do {
            let hostInfo = try await swiftBuildSession.session.buildTargetInfo(triple: d.toolchain.hostTriple)
            Signposter.track("Sending PIF to build service")
            try await swiftBuildSession.load(pif: snapshot.pif(hostInfo: hostInfo))
            self.runtimeResourcePath = try await d.toolchain.runtimeResourcePath
            self.hostInfo = hostInfo
        } catch {
            await swiftBuildSession.close()
            throw error
        }
        self.parameters = parameters
        self.swiftBuildSession = swiftBuildSession
        self.snapshot = snapshot
        self.projectDirectory = snapshot.directory
    }

    /// Must be called before deinit. Idempotent.
    func close() async {
        await swiftBuildSession.close()
    }

    /// Runs `body` with the project as loaded into the session, restricted to `scope`.
    nonisolated func withScope<R>(
        _ scope: BuildScope,
        _ body: (Scoped) async throws -> R
    ) async throws -> R {
        let targets = try scope.resolveTargets(in: snapshot)
        let scoped = Scoped(
            build: self,
            snapshot: snapshot,
            scope: scope,
            targets: targets,
            request: try await request(for: scope, targets: targets)
        )
        return try await body(scoped)
    }

    /// The build service's info for `triple`.
    ///
    /// Throws if `triple` is invalid.
    func targetInfo(triple: String) async throws -> SWBBuildTargetInfo {
        if let info = targetInfos[triple] { return info }
        let info = try await swiftBuildSession.session.buildTargetInfo(triple: triple)
        targetInfos[triple] = info
        return info
    }
}
