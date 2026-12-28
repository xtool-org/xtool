import Foundation
import Dependencies

private enum WorkingDirectoryKey: DependencyKey {
    static let liveValue: URL? = nil
    static let testValue: URL? = nil
}

extension DependencyValues {
    /// The directory that the current command runs in.
    ///
    /// This is the process's working directory, unless overridden: a project server runs
    /// commands on behalf of clients, so commands must resolve relative paths against
    /// this rather than the server process's working directory.
    ///
    /// This is always a directory URL, so paths can be resolved with `relativeTo:`.
    package var workingDirectory: URL {
        get {
            self[WorkingDirectoryKey.self]
                ?? URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
        }
        set {
            self[WorkingDirectoryKey.self] = newValue.hasDirectoryPath
                ? newValue
                : URL(filePath: newValue.path, directoryHint: .isDirectory)
        }
    }
}
