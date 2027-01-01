import Crypto
import Dependencies
import Foundation

extension DependencyValues {
    /// The directory containing every project's ``projectCacheDirectory(for:)``.
    package var projectCachesDirectory: URL {
        cacheDirectory.appending(path: "proj", directoryHint: .isDirectory)
    }

    /// The directory containing caches that every project shares.
    package var sharedCacheDirectory: URL {
        cacheDirectory.appending(path: "shared", directoryHint: .isDirectory)
    }

    /// Where xtool keeps its own state for the project in `project`, outside of the project itself.
    ///
    /// The directory is named after the project, to make it easy to identify, followed by a hash of
    /// the project's canonical path. The name's length is limited because it's part of the path of
    /// everything inside.
    package func projectCacheDirectory(for project: URL) -> URL {
        let project = project.canonicalProjectDirectory
        let hash = SHA256.hash(data: Data(project.path.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        // Tools can choke on paths with unusual characters. The hash accounts for what we leave out.
        let name = project.lastPathComponent
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) }
            .joined(separator: "-")
            .prefix(32)
        return projectCachesDirectory.appending(
            path: name.isEmpty ? hash : "\(name)-\(hash)", directoryHint: .isDirectory
        )
    }
}

extension URL {
    /// The project directory at this URL, spelled the same way no matter how it was reached.
    package var canonicalProjectDirectory: URL {
        URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.resolvingSymlinksInPath()
    }
}
