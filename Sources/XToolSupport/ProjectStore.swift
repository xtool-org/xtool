import XCLIUtils
import Dependencies
import Foundation

/// The projects that this process has loaded.
///
/// Keeping models here lets operations on the same project share state: within a single
/// command, or across commands in a long-lived xtool process.
actor ProjectStore {
    private struct Key: Hashable {
        var directory: String
        var options: ProjectModel.Options
    }

    private struct BuildWaiter {
        var id: UUID
        var continuation: CheckedContinuation<Void, any Error>
    }

    private var models: [Key: ProjectModel] = [:]
    /// The projects being built, by canonical directory, and the builds waiting for each in order.
    private var buildWaiters: [String: [BuildWaiter]] = [:]
    private var registeredShutdown = false
    private var isClosed = false

    /// The model for the project in `directory`.
    func model(directory: URL, options: ProjectModel.Options = ProjectModel.Options()) throws -> ProjectModel {
        guard !isClosed else { throw CancellationError() }
        if !registeredShutdown {
            registeredShutdown = true
            @Dependency(\.shutdownRegistry) var shutdownRegistry
            shutdownRegistry.register { await self.close() }
        }
        let directory = URL(filePath: directory.path, directoryHint: .isDirectory)
            .standardizedFileURL.resolvingSymlinksInPath()
        let key = Key(directory: directory.path, options: options)
        if let existing = models[key] { return existing }
        let model = ProjectModel(directory: directory, options: options)
        models[key] = model
        return model
    }

    /// Runs `body` once no other build of the project in `directory` is running in this process.
    ///
    /// Builds of a project share its build arena and output directory (even if they belong to
    /// different configured builds) but Swift Build doesn't serialize them. Cancellation takes effect
    /// immediately while waiting for another build.
    nonisolated func withExclusiveBuild<R: Sendable>(
        directory: URL,
        _ body: () async throws -> R
    ) async throws -> R {
        let path = URL(filePath: directory.path, directoryHint: .isDirectory)
            .standardizedFileURL.resolvingSymlinksInPath().path
        try await beginBuild(path: path)
        defer { await endBuild(path: path) }
        // we may have been cancelled just as it became our turn
        try Task.checkCancellation()
        return try await body()
    }

    private func beginBuild(path: String) async throws {
        guard buildWaiters[path] != nil else {
            buildWaiters[path] = []
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // If we're cancelled after this check, the handler can't run on the actor until
                // we've started waiting.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                buildWaiters[path]?.append(BuildWaiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelBuildWaiter(id: id, path: path) }
        }
    }

    private func cancelBuildWaiter(id: UUID, path: String) {
        // if it's not here, it's already that build's turn
        guard let index = buildWaiters[path]?.firstIndex(where: { $0.id == id }) else { return }
        buildWaiters[path]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func endBuild(path: String) {
        guard buildWaiters[path]?.isEmpty == false else {
            buildWaiters[path] = nil
            return
        }
        buildWaiters[path]?.removeFirst().continuation.resume()
    }

    /// Closes all models. Registered with ``ShutdownRegistry`` when the store is first used.
    func close() async {
        isClosed = true
        let models = self.models.values
        self.models.removeAll()
        for model in models { await model.close() }
    }
}

extension ProjectStore: DependencyKey {
    static var liveValue: ProjectStore { ProjectStore() }
    static var testValue: ProjectStore { ProjectStore() }
}

extension DependencyValues {
    var projectStore: ProjectStore {
        get { self[ProjectStore.self] }
        set { self[ProjectStore.self] = newValue }
    }
}
