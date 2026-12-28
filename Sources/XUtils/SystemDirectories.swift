import Foundation
import Dependencies

/// Well-known directories on the system.
package struct SystemDirectories: Sendable {
    /// The current user's home directory.
    package var home: URL
    /// The current user's cache directory: `~/Library/Caches` on macOS, and
    /// `$XDG_CACHE_HOME` (or `~/.cache`) on Linux.
    package var caches: URL

    package init(home: URL, caches: URL) {
        self.home = home
        self.caches = caches
    }
}

extension SystemDirectories: DependencyKey {
    package static let liveValue: SystemDirectories = {
        // NSHomeDirectory respects $HOME
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #if os(Linux)
        let caches: URL
        if let xdgCachePath = d.configuration[.cacheHome],
           (xdgCachePath as NSString).isAbsolutePath {
            caches = URL(fileURLWithPath: xdgCachePath, isDirectory: true)
        } else {
            caches = home.appending(path: ".cache", directoryHint: .isDirectory)
        }
        #else
        let caches = URL.cachesDirectory
        #endif
        return SystemDirectories(home: home, caches: caches)
    }()

    package static let testValue = SystemDirectories(
        // Tests must never see the real home directory, lest they find (and modify)
        // the developer's files. Point it somewhere that doesn't exist.
        home: URL(fileURLWithPath: "/nonexistent/xtool-test-home", isDirectory: true),
        // Lots of tests need temporary directories (which live in the cache directory)
        // so this has to be usable, but it shouldn't be the developer's real cache.
        caches: testCaches
    )

    private static var testCaches: URL {
        #if os(macOS)
        // Not the system temporary directory: it's behind a symlink (/var -> /private/var)
        // and paths under /private aren't handled consistently by tools that resolve symlinks.
        let parent = URL.cachesDirectory
        #else
        let parent = FileManager.default.temporaryDirectory
        #endif
        let tests = parent.appending(path: "xtool-tests", directoryHint: .isDirectory)
        // Tests leave things like build output in here. Give each process its own directory, so that it's
        // eventually deleted.
        let process = (try? TemporaryDirectory.claimProcessDirectory(in: tests)) ?? tests
        return process.appending(path: "caches", directoryHint: .isDirectory)
    }
}

extension DependencyValues {
    package var systemDirectories: SystemDirectories {
        get { self[SystemDirectories.self] }
        set { self[SystemDirectories.self] = newValue }
    }

    /// The directory where xtool persists its data, `~/.config/xtool`.
    public var persistentDirectory: URL {
        systemDirectories.home.appending(path: ".config/xtool", directoryHint: .isDirectory)
    }

    /// The directory where xtool stores caches and temporary files.
    ///
    /// This is inside ``SystemDirectories/caches`` unless overridden with `XTL_TMPDIR`.
    package var cacheDirectory: URL {
        if let tmpdir = configuration[.xtoolTemporaryDirectory], !tmpdir.isEmpty {
            return URL(fileURLWithPath: tmpdir, isDirectory: true)
                .appending(path: "sh.xtool", directoryHint: .isDirectory)
        }
        #if os(Linux)
        return systemDirectories.caches.appending(path: "xtool", directoryHint: .isDirectory)
        #else
        return systemDirectories.caches.appending(path: "sh.xtool", directoryHint: .isDirectory)
        #endif
    }
}
