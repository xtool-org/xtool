import Dependencies
import Foundation
import SwiftBuild
import XUtils

/// A project configured for building with a particular set of ``Parameters``.
///
/// This is the configure-time half of a build, akin to a CMake build tree: it's set up once,
/// and then any number of operations run against it, each with its own ``BuildScope``
/// (see ``withScope(_:_:)``). Each configured build has its own Swift Build session.
///
/// If the configured build belongs to a ``ProjectModel``, it keeps the PIF in its session up to
/// date with the project. Updates wait until no operation is using the session, so that
/// operations see a consistent view of the project.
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
    private let model: ProjectModel?

    /// The snapshot whose PIF is loaded into the session.
    private(set) var snapshot: ProjectSnapshot

    /// The number of operations using the session.
    private var leases = 0
    /// Continuations waiting for ``leases`` to drop to zero.
    private(set) var drainWaiters: [CheckedContinuation<Void, Never>] = []
    /// An in-progress update to a newer snapshot.
    private var pendingUpdate: Task<Void, any Error>?
    /// The build service's info for each triple that's been built for.
    private var targetInfos: [String: SWBBuildTargetInfo] = [:]

    init(snapshot: ProjectSnapshot, parameters: Parameters, model: ProjectModel? = nil) async throws {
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
        self.model = model
    }

    /// Must be called before deinit. Idempotent.
    func close() async {
        await swiftBuildSession.close()
    }

    /// Loads `snapshot`'s PIF into the session, unless the session already has a newer one.
    ///
    /// Waits for operations that are using the session to finish first.
    func update(to snapshot: ProjectSnapshot) async throws {
        while snapshot.generation > self.snapshot.generation {
            if let pendingUpdate {
                try await pendingUpdate.value
                continue
            }
            precondition(
                snapshot.directory == projectDirectory,
                "A project session can't switch projects: the build request depends on the project directory."
            )
            let task = Task {
                // Clear this before anything waiting on the task resumes. Awaiting a finished task doesn't
                // suspend, so a waiter that still saw it would loop forever without giving up the actor.
                defer { pendingUpdate = nil }
                await waitForLeasesToDrain()
                try await swiftBuildSession.load(pif: snapshot.pif(hostInfo: hostInfo))
                self.snapshot = snapshot
            }
            pendingUpdate = task
            try await task.value
        }
    }

    /// Runs `body` with the project as loaded into the session, restricted to `scope`.
    ///
    /// If the configured build belongs to a ``ProjectModel``, the project is reloaded first if it
    /// has changed. The session won't be updated while `body` is running, so `body` mustn't call
    /// `withScope` on the same configured build: if the project changed, the nested call would
    /// wait for the outer one to finish.
    nonisolated func withScope<R>(
        _ scope: BuildScope,
        _ body: (Scoped) async throws -> R
    ) async throws -> R {
        if let model {
            try await update(to: model.snapshot())
        }
        let snapshot = try await acquireLease()
        do {
            let targets = try scope.resolveTargets(in: snapshot)
            let scoped = Scoped(
                build: self,
                snapshot: snapshot,
                scope: scope,
                targets: targets,
                request: try await request(for: scope, targets: targets)
            )
            let result = try await body(scoped)
            await releaseLease()
            return result
        } catch {
            await releaseLease()
            throw error
        }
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

    private func acquireLease() async throws -> ProjectSnapshot {
        // updates take priority, so that a steady stream of operations can't starve them
        while let pendingUpdate {
            try await pendingUpdate.value
        }
        leases += 1
        return snapshot
    }

    private func releaseLease() {
        leases -= 1
        guard leases == 0 else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForLeasesToDrain() async {
        guard leases > 0 else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }
}
