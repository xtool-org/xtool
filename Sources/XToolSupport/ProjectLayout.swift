import Dependencies
import Foundation
import XUtils

/// Where xtool puts the files that it generates for a project.
///
/// Things that people look for go in the project's `xtool` directory. Build output is large, and only makes
/// sense to the machine that built it, so it goes in the project's ``ProjectCache`` instead.
struct ProjectLayout: Sendable {
    /// `xtool` in the project directory. Contains the finished app.
    let output: URL
    /// The project's ``ProjectCache``, which contains its build output.
    ///
    /// Depends on where the project is, so if it's moved or copied then it gets a new one.
    let cache: URL
    /// Caches that aren't specific to a project, like modules from the SDK. See ``SharedCache``.
    let shared: URL
    /// The canonical path of the project directory.
    private let project: URL

    init(project: URL) {
        self.project = project.canonicalProjectDirectory
        output = project.appending(path: "xtool", directoryHint: .isDirectory)
        cache = ProjectCache(project: project).directory
        shared = SharedCache().directory
    }

    /// Our own files that have to be in the project directory.
    ///
    /// The leading dot matters: SwiftPM treats other directories as sources if a target's path is the
    /// package root, and it follows symlinks.
    var scratch: URL { output.appending(path: ".xtool-tmp", directoryHint: .isDirectory) }
    /// Where the app is assembled before replacing the previous one. On the same volume, so that's atomic.
    var staging: URL { scratch.appending(path: "copy-stage", directoryHint: .isDirectory) }
    /// A symlink to ``cache``, to make it easy to find. xtool itself never follows it.
    var buildLink: URL { scratch.appending(path: "build", directoryHint: .notDirectory) }

    var derivedData: URL { cache.appending(path: "DerivedData", directoryHint: .isDirectory) }
    var index: URL { derivedData.appending(path: "Index.noindex", directoryHint: .isDirectory) }
    /// Index data written by compilers. As with Xcode, builds and editors share this.
    var indexStore: URL { index.appending(path: "DataStore", directoryHint: .isDirectory) }
    /// The editor's database, which it derives from ``indexStore``.
    var indexDatabase: URL {
        index.appending(path: "UniDB/\(project.lastPathComponent).xcindex", directoryHint: .isDirectory)
    }
    var hotReload: URL { cache.appending(path: "HotReload", directoryHint: .isDirectory) }
    /// Inputs to the build that we generate.
    var generated: URL { cache.appending(path: "Generated", directoryHint: .isDirectory) }

    func install(triple: String) -> URL {
        cache.appending(path: "Install/\(triple)", directoryHint: .isDirectory)
    }

    /// Directories that depend on where the project is, and what compilers should call them instead.
    ///
    /// This lets copies of a project share compiled output, but it means that debug info doesn't have the real paths.
    /// See ``writePrefixMap()``.
    var prefixMap: [(path: String, prefix: String)] {
        [
            (cache, "/^cache"),
            (project, "/^project"),
            // the working directory when compiling packages, and where local dependencies often are
            (project.deletingLastPathComponent(), "/^parent"),
        ].map { ($0.path, $1) }
            // `/` would match everything, and `=` separates the path from its prefix
            .filter { path, _ in path != "/" && !path.contains("=") }
    }

    /// Saves ``prefixMap`` where LLDB looks for it, i.e. in a directory that contains the finished app.
    func writePrefixMap() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let map = Dictionary(uniqueKeysWithValues: prefixMap.map { ($0.prefix, $0.path) })
        try encoder.encode(map).write(to: output.appending(path: "compilation-prefix-map.json"), options: .atomic)
    }

    /// Creates ``cache`` and its link, and cleans up after older versions of xtool.
    func prepare() throws {
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        removeLegacyBuildOutput()
        updateBuildLink()
    }

    /// Points ``buildLink`` at ``cache``, e.g. if the project was moved or copied.
    func updateBuildLink() {
        guard !isLinked else { return }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            // This might be a real directory, if whatever copied the project followed the link.
            if buildLink.fileOrSymlinkExists { try FileManager.default.removeItem(at: buildLink) }
            try FileManager.default.createSymbolicLink(atPath: buildLink.path, withDestinationPath: cache.path)
        } catch {
            // someone else may have beaten us to it
            guard !isLinked else { return }
            d.out.print("warning: Could not link '\(buildLink.path)' to the build directory: \(error)")
        }
    }

    private var isLinked: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: buildLink.path)) == cache.path
    }

    /// Removes the build output that older versions of xtool kept in the project directory.
    ///
    /// Returns whether there was any.
    @discardableResult
    func removeLegacyBuildOutput() -> Bool {
        var removed = false
        for name in ["DerivedData", "Install", "HotReload", "index-store"] {
            let url = scratch.appending(path: name)
            guard url.fileOrSymlinkExists, (try? FileManager.default.removeItem(at: url)) != nil else { continue }
            removed = true
        }
        return removed
    }
}
