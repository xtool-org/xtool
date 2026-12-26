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

    private var models: [Key: ProjectModel] = [:]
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
