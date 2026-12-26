import Foundation
import Dependencies
import XInputTracking

/// Loads projects, recording the files that they're loaded from.
enum ProjectLoader {
    /// The outcome of an attempt to load a project.
    struct Attempt: Sendable {
        var result: Result<ProjectSnapshot, any Error>
        /// The files that the attempt read, even if it failed.
        ///
        /// If loading failed, a change to one of these files might fix it.
        var inputs: RecordedInputs
    }

    /// Discovers and loads the project in `directory`.
    static func load(directory: URL) async throws -> ProjectSnapshot {
        try await attempt(directory: directory).result.get()
    }

    /// Discovers and loads the project in `directory`, capturing failures.
    static func attempt(directory: URL) async -> Attempt {
        let recorder = InputRecorder()
        let result: Result<ProjectSnapshot, any Error>
        do {
            var snapshot = try await withDependencies {
                $0.inputRecorder = recorder
            } operation: {
                let project = try await XToolProject.discover(start: directory)
                return try await project.load()
            }
            snapshot.inputs = recorder.inputs
            result = .success(snapshot)
        } catch {
            result = .failure(error)
        }
        return Attempt(result: result, inputs: recorder.inputs)
    }
}
