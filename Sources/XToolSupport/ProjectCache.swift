import ConcurrencyExtras
import Dependencies
import Foundation
import Projserver
import XCLIUtils
import XUtils

/// A project's directory in xtool's cache. See ``DependencyValues/projectCacheDirectory(for:)``.
///
/// Contains the project's build output (see ``ProjectLayout``) and its server's files.
struct ProjectCache: Sendable {
    /// Describes the project that a cache belongs to.
    struct Info: Codable, Equatable {
        var project: String
        var lastUsed: Date
    }

    /// How long to keep the cache of a project that isn't being used.
    static let unusedLifetime: TimeInterval = 30 * day
    /// How long to keep the cache of a project that no longer exists.
    ///
    /// This isn't zero because the project might come back, e.g. if it's on an external drive.
    static let orphanLifetime: TimeInterval = 7 * day
    private static let day: TimeInterval = 24 * 60 * 60
    /// Caches are renamed to this, followed by a UUID, before they're deleted.
    private static let trashPrefix = ".deleted-"

    let directory: URL

    init(project: URL) {
        self.init(directory: d.projectCacheDirectory(for: project))
    }

    private init(directory: URL) {
        self.directory = directory
    }

    var infoURL: URL { directory.appending(path: "project.json") }
    /// Shared by everyone who's using the cache, and exclusive to anyone deleting it.
    var lockURL: URL { directory.appending(path: "build.lock") }

    var info: Info? {
        try? JSONDecoder().decode(Info.self, from: Data(contentsOf: infoURL))
    }

    func write(_ info: Info) throws {
        try JSONEncoder().encode(info).write(to: infoURL, options: .atomic)
    }

    /// Deletes the cache. Returns `false` if there isn't one.
    func clean() throws -> Bool {
        guard directory.dirExists else { return false }
        guard try delete() else {
            throw Console.Error("Another xtool process is using this project. Try again once it exits.")
        }
        return true
    }

    /// Returns `false` if the cache is in use, or if `condition` is false once we know that it isn't.
    fileprivate func delete(if condition: () -> Bool = { true }) throws -> Bool {
        guard let buildLock = try FileDescriptor.tryLockingFile(at: lockURL, mode: .exclusive) else { return false }
        defer { try? buildLock.unlockAndClose() }
        let serverLockURL = ProjserverClient.lockURL(in: directory)
        guard let serverLock = try FileDescriptor.tryLockingFile(at: serverLockURL, mode: .exclusive) else { return false }
        defer { try? serverLock.unlockAndClose() }
        guard condition() else { return false }
        try Self.deleteAtomically(directory)
        return true
    }

    /// Deletes a cache whose locks we have.
    ///
    /// Our locks stop applying once their files are gone. This moves everything at once so that we don't
    /// delete the files of someone who starts using the cache after that.
    fileprivate static func deleteAtomically(_ directory: URL) throws {
        // pruning finishes this if we get interrupted
        let trash = d.projectCachesDirectory
            .appending(path: "\(trashPrefix)\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: d.projectCachesDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: directory, to: trash)
        try emptyTrash(trash)
    }

    /// Finishes deleting a cache that's been renamed.
    ///
    /// We can't tell whether whoever renamed it is still working on it, so several of us may do this at once.
    private static func emptyTrash(_ trash: URL) throws {
        repeat {
            do {
                try FileManager.default.removeItem(at: trash)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                // Someone else deleted one of the files before we could. Keep going, because they may have
                // stopped for the same reason.
            }
        } while trash.fileOrSymlinkExists
    }

    /// Every project's cache, including those of projects that no longer exist.
    fileprivate static func all() -> [ProjectCache] {
        contents().filter { !$0.lastPathComponent.hasPrefix(".") }.map(ProjectCache.init(directory:))
    }

    private static func contents() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: d.projectCachesDirectory, includingPropertiesForKeys: nil
        )) ?? []
    }
}

/// Caches that every project shares, because their contents only depend on the SDK and toolchain.
///
/// Swift Build manages the contents, as it does for Xcode in the root of `~/Library/Developer/Xcode/DerivedData`.
struct SharedCache: Sendable {
    let directory: URL

    init() {
        directory = d.sharedCacheDirectory
    }

    /// Shared by everyone who's using any project's cache, and exclusive to anyone deleting this one.
    var lockURL: URL { directory.appending(path: "build.lock") }

    /// Deletes this and every project's cache. Returns `false` if there weren't any.
    static func cleanAll() throws -> Bool {
        let shared = SharedCache()
        let existed = shared.directory.dirExists
        // Everyone who uses a project needs this too, so nobody can start until we're done.
        let inUse = Console.Error("Another xtool process is using the cache. Try again once it exits.")
        guard let lock = try FileDescriptor.tryLockingFile(at: shared.lockURL, mode: .exclusive) else { throw inUse }
        defer { try? lock.unlockAndClose() }
        let projects = ProjectCache.all()
        for project in projects {
            guard try project.delete() else { throw inUse }
        }
        try ProjectCache.deleteAtomically(shared.directory)
        return existed || !projects.isEmpty
    }
}

// MARK: Leases

extension ProjectCache {
    /// Prevents a project's cache from being deleted while it's in use.
    final class Lease: Sendable {
        private let cache: ProjectCache
        private let project: String
        private let locks: LockIsolated<[FileDescriptor]>

        fileprivate init(cache: ProjectCache, project: String, locks: [FileDescriptor]) {
            self.cache = cache
            self.project = project
            self.locks = LockIsolated(locks)
        }

        deinit { release() }

        /// Idempotent.
        func release() {
            locks.withValue { locks in
                guard !locks.isEmpty else { return }
                // we may have had this for a long time
                try? cache.write(Info(project: project, lastUsed: Date()))
                for lock in locks { try? lock.unlockAndClose() }
                locks = []
            }
        }
    }

    /// Starts using the cache of the project in `project`, and the ``SharedCache``.
    ///
    /// Waits for anyone who's deleting them.
    static func lease(project: URL) async throws -> Lease {
        let cache = ProjectCache(project: project)
        let sharedLock = try await lock(SharedCache().lockURL)
        let projectLock: FileDescriptor
        do {
            projectLock = try await lock(cache.lockURL)
        } catch {
            try? sharedLock.unlockAndClose()
            throw error
        }
        let path = project.canonicalProjectDirectory.path
        let lease = Lease(cache: cache, project: path, locks: [projectLock, sharedLock])
        try cache.write(Info(project: path, lastUsed: Date()))
        return lease
    }

    private static func lock(_ url: URL) async throws -> FileDescriptor {
        while true {
            if let lock = try FileDescriptor.tryLockingFile(at: url, mode: .shared) { return lock }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

// MARK: Garbage collection

extension ProjectCache {
    /// Deletes caches that haven't been used in a while, at most once a day.
    static func pruneIfNeeded(now: Date = Date()) {
        let root = d.projectCachesDirectory
        let marker = root.appending(path: ".last-pruned")
        if let last = modificationDate(of: marker), now.timeIntervalSince(last) < day { return }
        guard (try? Data().write(to: marker)) != nil else { return }
        prune(now: now)
    }

    static func prune(now: Date = Date()) {
        for directory in contents() where directory.lastPathComponent.hasPrefix(trashPrefix) {
            // whoever was deleting this may have been interrupted
            try? emptyTrash(directory)
        }
        // the rest are still worth deleting if one fails
        for cache in all() { try? cache.deleteIfExpired(now: now) }
    }

    private func deleteIfExpired(now: Date) throws {
        // If the project has never been built, there's only a server's files.
        guard let lastUsed = info?.lastUsed ?? Self.modificationDate(of: directory),
              isExpired(lastUsed: lastUsed, now: now) else { return }
        // someone may use it before we get the locks
        _ = try delete { info.map { isExpired(lastUsed: $0.lastUsed, now: now) } ?? true }
    }

    private func isExpired(lastUsed: Date, now: Date) -> Bool {
        let projectExists = info.map { FileManager.default.fileExists(atPath: $0.project) } ?? false
        return now.timeIntervalSince(lastUsed) > (projectExists ? Self.unusedLifetime : Self.orphanLifetime)
    }

    private static func modificationDate(of url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}
