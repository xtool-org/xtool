import ConcurrencyExtras
import Dependencies
import Foundation
import XInputTracking
import XUtils

/// A project that stays up to date with the files it's loaded from.
///
/// Models are shared via ``ProjectStore``, so that operations on the same project (e.g. the
/// commands run by a long-lived xtool process, and the build server) share snapshots and configured builds.
actor ProjectModel {
    struct Options: Hashable, Sendable {
        /// Disables the sandbox when evaluating Swift Package manifests.
        var disableSandbox = false
        /// Where Xcode projects keep their package checkouts. If nil, they're in the project's derived data.
        var sourcePackagesDirectory: URL?
    }

    enum Update: Sendable {
        case loaded(ProjectSnapshot)
        case failed(any Error)
    }

    nonisolated let directory: URL
    nonisolated let options: Options

    /// The outcome of the most recent load.
    private var latest: ProjectLoader.Attempt?
    /// The most recent snapshot that loaded successfully.
    private(set) var lastSnapshot: ProjectSnapshot?
    private var generation = 0
    private(set) var reload: Reload?
    private(set) var builds: [ConfiguredBuild.Parameters: SharedBuild] = [:]
    private var subscribers: [UUID: AsyncStream<Update>.Continuation] = [:]
    private var isClosed = false
    /// Taken by the first load, and kept until we're closed: configured builds rely on their build output.
    private var cacheLease: ProjectCache.Lease?

    struct Reload {
        let id = UUID()
        var task: Task<Void, Never>
        fileprivate var output: BroadcastOutput
        var waiters = 0
        /// Whether we stopped the reload because nobody was waiting for it.
        var isAbandoned = false
    }

    struct SharedBuild {
        var task: Task<ConfiguredBuild, any Error>
        var waiters = 0
        var isReady = false
    }

    init(directory: URL, options: Options = Options()) {
        self.directory = directory
        self.options = options
    }

    /// The project as it currently is on disk.
    ///
    /// Reloads the project if any of the files it was loaded from have changed, or if
    /// the last attempt to load it failed.
    func snapshot() async throws -> ProjectSnapshot {
        try await refresh(retryingFailures: true)
        guard let latest else { throw CancellationError() }
        return try latest.result.get()
    }

    /// Reloads the project if any of the files it was loaded from have changed.
    ///
    /// Unlike ``snapshot()``, this doesn't retry failed loads unless their inputs change.
    ///
    /// Returns whether the project loaded successfully. If not, ``lastSnapshot`` is out of date.
    func refresh() async -> Bool {
        do {
            try await refresh(retryingFailures: false)
            _ = try latest?.result.get()
            return true
        } catch {
            return false
        }
    }

    /// Whether changes to these files could make the project stale.
    ///
    /// This is a cheap check: use ``refresh()`` to find out whether the project actually changed.
    func isAffected(by changes: [(path: String, kind: RecordedInputs.ChangeKind)]) -> Bool {
        guard let inputs = latest?.inputs else { return true }
        return changes.contains { change in
            if inputs.isAffected(by: change.path, kind: change.kind) { return true }
            // the change may refer to the file via a symlink, e.g. /tmp rather than /private/tmp
            let url = URL(filePath: change.path)
            let resolved = url.deletingLastPathComponent().resolvingSymlinksInPath()
                .appending(path: url.lastPathComponent).path
            return resolved != change.path && inputs.isAffected(by: resolved, kind: change.kind)
        }
    }

    /// Whether any of the files the project was loaded from have changed since it was loaded.
    func isStale() -> Bool {
        latest?.inputs.firstChange() != nil
    }

    private func refresh(retryingFailures: Bool) async throws {
        var retryingFailures = retryingFailures
        while true {
            guard !isClosed else { throw CancellationError() }
            if let reload {
                try await join(reload)
                // A load that finished after we were called is as good as a retry, unless it was
                // abandoned before we joined it. But keep going if it's stale: files may have
                // changed while it was loading.
                if !reload.isAbandoned { retryingFailures = false }
                continue
            }
            if let latest {
                let failed = if case .failure = latest.result { true } else { false }
                if !(failed && retryingFailures) && latest.inputs.firstChange() == nil { return }
            }
            startReload()
        }
    }

    private func startReload() {
        let output = BroadcastOutput()
        let task = Task { @concurrent [directory, options] in
            let attempt = await withDependencies {
                $0.out = output.commandOutput
                $0.swiftPMPIFDumper.disableManifestSandbox = options.disableSandbox
                $0.swiftPMPIFDumper.sourcePackagesDirectory = options.sourcePackagesDirectory
            } operation: {
                do {
                    try await self.prepareCache()
                } catch {
                    return ProjectLoader.Attempt(result: .failure(error), inputs: RecordedInputs())
                }
                return await ProjectLoader.attempt(directory: directory)
            }
            await self.finishReload(attempt)
        }
        reload = Reload(task: task, output: output)
    }

    /// Makes sure that the project's cache exists, and that nobody deletes it while we're using it.
    private func prepareCache() async throws {
        // reloads are serialized, so nobody else is doing this
        if cacheLease == nil {
            cacheLease = try await ProjectCache.lease(project: directory)
            // this can take a while, and nothing depends on it
            Task(priority: .background) { @concurrent in ProjectCache.pruneIfNeeded() }
        }
        try ProjectLayout(project: directory).prepare()
    }

    /// Waits for `reload` to finish, showing its output to the caller.
    private func join(_ reload: Reload) async throws {
        @Dependency(\.out) var out
        let outputID = reload.output.add(out)
        self.reload?.waiters += 1
        await withTaskCancellationHandler {
            await reload.task.value
        } onCancel: {
            Task { await self.leave(reload.id) }
        }
        reload.output.remove(outputID)
        try Task.checkCancellation()
    }

    /// Cancels a reload once nobody is waiting for it.
    private func leave(_ id: UUID) {
        guard reload?.id == id else { return }
        reload?.waiters -= 1
        if reload?.waiters == 0 { abandonReload() }
    }

    private func abandonReload() {
        reload?.isAbandoned = true
        reload?.task.cancel()
    }

    private func finishReload(_ attempt: ProjectLoader.Attempt) {
        let isAbandoned = reload?.isAbandoned == true
        reload = nil
        // Being cancelled says nothing about the project, so leave it for the next caller to load.
        if isAbandoned, case .failure = attempt.result { return }
        var attempt = attempt
        let update: Update
        switch attempt.result {
        case .success(var snapshot):
            generation += 1
            snapshot.generation = generation
            attempt.result = .success(snapshot)
            lastSnapshot = snapshot
            update = .loaded(snapshot)
        case .failure(let error):
            update = .failed(error)
        }
        latest = attempt
        for subscriber in subscribers.values { subscriber.yield(update) }
    }

    /// Updates as the project is reloaded.
    func updates() -> AsyncStream<Update> {
        let (stream, continuation) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        if isClosed {
            continuation.finish()
        } else {
            subscribers[id] = continuation
        }
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
    }

    /// The project configured with `parameters`, shared with other users of the model.
    ///
    /// Use ``ConfiguredBuild/withScope(_:_:)`` to access the project: it keeps the configured
    /// build up to date with the project.
    func configuredBuild(for parameters: ConfiguredBuild.Parameters) async throws -> ConfiguredBuild {
        guard !isClosed else { throw CancellationError() }
        let task: Task<ConfiguredBuild, any Error>
        if let existing = builds[parameters] {
            task = existing.task
        } else {
            task = Task {
                let build = try await self.makeConfiguredBuild(for: parameters)
                guard !Task.isCancelled else {
                    await build.close()
                    throw CancellationError()
                }
                self.builds[parameters]?.isReady = true
                return build
            }
            builds[parameters] = SharedBuild(task: task)
        }
        builds[parameters]?.waiters += 1
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { await self.leave(task, for: parameters) }
            }
        } catch {
            // let the next caller try again
            if builds[parameters]?.task == task { builds[parameters] = nil }
            throw error
        }
    }

    /// Stops configuring a build once nobody is waiting for it.
    private func leave(_ task: Task<ConfiguredBuild, any Error>, for parameters: ConfiguredBuild.Parameters) {
        guard let build = builds[parameters], build.task == task, !build.isReady else { return }
        builds[parameters]?.waiters -= 1
        guard build.waiters == 1 else { return }
        task.cancel()
        builds[parameters] = nil
    }

    /// The project configured with `parameters`, owned by the caller, who must close it.
    func makeConfiguredBuild(for parameters: ConfiguredBuild.Parameters) async throws -> ConfiguredBuild {
        try await ConfiguredBuild(snapshot: snapshot(), parameters: parameters, model: self)
    }

    func close() async {
        isClosed = true
        abandonReload()
        await reload?.task.value
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers.removeAll()
        let builds = self.builds.values
        self.builds.removeAll()
        for build in builds {
            await (try? build.task.value)?.close()
        }
        cacheLease?.release()
        cacheLease = nil
    }
}

/// Sends output to everyone waiting on an operation, including output from before they started waiting.
private final class BroadcastOutput: Sendable {
    private struct State {
        var history: [(Data, CommandOutput.Stream)] = []
        /// Each output is locked while it's written to, separately from the rest of the state.
        var outputs: [UUID: LockIsolated<CommandOutput>] = [:]
    }

    private let state = LockIsolated(State())

    var commandOutput: CommandOutput {
        CommandOutput { data, stream, flush in
            let outputs = self.state.withValue { state in
                state.history.append((data, stream))
                return Array(state.outputs.values)
            }
            for output in outputs { output.withValue { $0.write(data, stream, flush) } }
        }
    }

    func add(_ output: CommandOutput) -> UUID {
        let id = UUID()
        let output = LockIsolated(output)
        // new output has to wait until we've replayed the history
        output.withValue { lockedOutput in
            let history = state.withValue { state in
                state.outputs[id] = output
                return state.history
            }
            for (data, stream) in history { lockedOutput.write(data, stream, false) }
        }
        return id
    }

    func remove(_ id: UUID) {
        state.withValue { _ = $0.outputs.removeValue(forKey: id) }
    }
}
