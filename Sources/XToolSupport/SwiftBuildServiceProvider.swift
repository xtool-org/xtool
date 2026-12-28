import SwiftBuild
import Dependencies

/// The process's Swift Build service, shared by every ``SwiftBuildSession``.
///
/// Shutting down a service clears Swift Build's in-memory caches across the whole process, including
/// the build descriptions of every other session. So rather than giving each session its own service,
/// keep a single one alive for as long as any session needs it. Otherwise closing one session (e.g.
/// when a build server exits) could break the others: build descriptions are written to disk lazily,
/// so one that's cleared from memory too early is gone until it's recomputed.
actor SwiftBuildServiceProvider {
    private var service: Task<SWBBuildService, any Error>?
    /// The shutdown of the previous service.
    private var shutdown: Task<Void, Never>?
    private var users = 0

    /// The shared service. Call ``release()`` once you're done with it.
    func acquire() async throws -> SWBBuildService {
        users += 1
        let task: Task<SWBBuildService, any Error>
        if let service {
            task = service
        } else {
            task = Task { [shutdown] in
                // the old service clears the new one's caches if it's still shutting down
                await shutdown?.value
                return try await SWBBuildService(connectionMode: .xtool)
            }
            service = task
        }
        do {
            return try await task.value
        } catch {
            users -= 1
            // let the next caller try again
            if service == task { service = nil }
            throw error
        }
    }

    /// Shuts down the service once nobody is using it.
    func release() async {
        users -= 1
        guard users == 0, let service else { return }
        self.service = nil
        let shutdown = Task {
            guard let service = try? await service.value else { return }
            await service.close()
        }
        self.shutdown = shutdown
        await shutdown.value
    }
}

extension SwiftBuildServiceProvider: DependencyKey {
    static let liveValue = SwiftBuildServiceProvider()
    // Tests run in parallel in one process, so they have to share the service too.
    static var testValue: SwiftBuildServiceProvider { liveValue }
}

extension DependencyValues {
    var swiftBuildServiceProvider: SwiftBuildServiceProvider {
        get { self[SwiftBuildServiceProvider.self] }
        set { self[SwiftBuildServiceProvider.self] = newValue }
    }
}
