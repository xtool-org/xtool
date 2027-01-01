import Foundation
import Dependencies
import XUtils

enum Components {
    /// The directory under which all components are stored.
    static var directory: URL {
        d.persistentDirectory.appending(path: "components", directoryHint: .isDirectory)
    }

    /// Atomically-ish replaces `destination` with the contents of `staging`.
    static func replace(_ destination: URL, with staging: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    /// Prepares a fresh, empty staging directory for the component at `destination`.
    static func prepareStagingDirectory(for destination: URL) throws -> URL {
        let staging = destination.deletingLastPathComponent()
            .appending(path: "\(destination.lastPathComponent).tmp", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }
}
