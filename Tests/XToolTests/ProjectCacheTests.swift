import Dependencies
import Foundation
import Projserver
import Testing
import XCLIUtils
import XUtils
@testable import XToolSupport

struct ProjectCacheTests {
    private static let day: TimeInterval = 24 * 60 * 60

    @Test(.timeLimit(.minutes(1)))
    func leasesPreventCleaning() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        let cache = ProjectCache(project: temporary.url)
        #expect(try !cache.clean())
        // more than one process can use a project at once
        let first = try await ProjectCache.lease(project: temporary.url)
        let second = try await ProjectCache.lease(project: temporary.url)
        try makeOutput(in: cache)
        #expect(throws: Console.Error.self) { try cache.clean() }
        first.release()
        first.release()
        #expect(throws: Console.Error.self) { try cache.clean() }
        #expect(output(in: cache).dirExists)
        second.release()
        #expect(try cache.clean())
        #expect(!cache.directory.fileOrSymlinkExists)
        #expect(try !cache.clean())
        // and it still works afterwards
        try await ProjectCache.lease(project: temporary.url).release()
        #expect(cache.directory.dirExists)
    }

    /// Processes that are being spawned briefly have a copy of all our descriptors.
    @Test
    func unlockingAffectsCopiesOfTheDescriptor() throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        let url = temporary.url.appending(path: "file.lock")
        let lock = try #require(try FileDescriptor.tryLockingFile(at: url, mode: .exclusive))
        let copy = try lock.duplicate()
        defer { try? copy.close() }
        #expect(try FileDescriptor.tryLockingFile(at: url, mode: .exclusive) == nil)
        try lock.unlockAndClose()
        let next = try #require(try FileDescriptor.tryLockingFile(at: url, mode: .exclusive))
        try next.unlockAndClose()
    }

    @Test(.timeLimit(.minutes(1)))
    func lockingToleratesDeletion() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        let directory = temporary.url.appending(path: "cache")
        let url = directory.appending(path: "file.lock")
        for _ in 0..<2000 {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            async let deletion = Task { @concurrent in rmdir(directory.path) }.value
            let lock = try #require(try FileDescriptor.tryLockingFile(at: url, mode: .exclusive))
            _ = await deletion
            #expect(FileManager.default.fileExists(atPath: url.path))
            try FileManager.default.removeItem(at: url)
            try lock.unlockAndClose()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func leasesWaitForCleaning() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        let cache = ProjectCache(project: temporary.url)
        let lock = try #require(try FileDescriptor.tryLockingFile(at: cache.lockURL, mode: .exclusive))
        let cancelled = Task { try await ProjectCache.lease(project: temporary.url) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let waiting = Task { try await ProjectCache.lease(project: temporary.url) }
        // this is how expired caches are deleted
        try FileManager.default.moveItem(at: cache.directory, to: temporary.url.appending(path: "trash"))
        try lock.unlockAndClose()
        let lease = try await waiting.value
        #expect(try FileDescriptor.tryLockingFile(at: cache.lockURL, mode: .exclusive) == nil)
        lease.release()
    }

    @Test(.timeLimit(.minutes(1)))
    func leasesRecordWhenTheProjectWasUsed() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        let cache = ProjectCache(project: temporary.url)
        let start = Date()
        let lease = try await ProjectCache.lease(project: temporary.url)
        let info = try #require(cache.info)
        #expect(info.project == temporary.url.canonicalProjectDirectory.path)
        #expect(info.lastUsed >= start)
        lease.release()
        #expect(try #require(cache.info).lastUsed > info.lastUsed)
    }

    @Test(arguments: [
        (age: 29.0, projectExists: true, isDeleted: false),
        (31, true, true),
        (6, false, false),
        (8, false, true),
    ])
    func unusedCachesExpire(age: Double, projectExists: Bool, isDeleted: Bool) throws {
        try withCaches { directory in
            let project = directory.appending(path: "App")
            if projectExists { try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true) }
            let cache = ProjectCache(project: project)
            try makeOutput(in: cache)
            let now = Date()
            try cache.write(.init(project: project.path, lastUsed: now - age * Self.day))
            ProjectCache.prune(now: now)
            #expect(cache.directory.dirExists == !isDeleted)
            #expect(output(in: cache).dirExists == !isDeleted)
        }
    }

    @Test(arguments: [false, true])
    func cachesInUseDoNotExpire(isServer: Bool) throws {
        try withCaches { directory in
            let cache = ProjectCache(project: directory.appending(path: "App"))
            try makeOutput(in: cache)
            try cache.write(.init(project: "/nonexistent", lastUsed: .distantPast))
            let lockURL = isServer ? ProjserverClient.lockURL(in: cache.directory) : cache.lockURL
            let lock = try #require(try FileDescriptor.tryLockingFile(at: lockURL, mode: isServer ? .exclusive : .shared))
            ProjectCache.prune()
            #expect(output(in: cache).dirExists)
            try lock.unlockAndClose()
            ProjectCache.prune()
            #expect(!cache.directory.dirExists)
        }
    }

    @Test
    func interruptedDeletionsAreFinished() throws {
        try withCaches { directory in
            let cache = ProjectCache(project: directory.appending(path: "App"))
            try makeOutput(in: cache)
            let root = cache.directory.deletingLastPathComponent()
            try FileManager.default.moveItem(at: cache.directory, to: root.appending(path: ".deleted-1"))
            ProjectCache.prune()
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    /// Pruning can't tell whether a deletion was interrupted, or is still going.
    @Test(.timeLimit(.minutes(1)))
    func cleaningToleratesPruning() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        try await withDependencies {
            $0.systemDirectories.caches = temporary.url.appending(path: "caches")
        } operation: {
            let cache = ProjectCache(project: temporary.url.appending(path: "App"))
            let pruning = Task { @concurrent in
                while !Task.isCancelled { ProjectCache.prune() }
            }
            defer { pruning.cancel() }
            for _ in 0..<20 {
                try makeOutput(in: cache)
                for index in 0..<200 {
                    try Data().write(to: output(in: cache).appending(path: "\(index).o"))
                }
                #expect(try cache.clean())
                #expect(!cache.directory.dirExists)
            }
            pruning.cancel()
            await pruning.value
            let root = cache.directory.deletingLastPathComponent()
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    /// A server creates the directory, but nothing else might ever use it.
    @Test
    func cachesWithoutProjectsExpire() throws {
        try withCaches { directory in
            let cache = ProjectCache(project: directory.appending(path: "App"))
            try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
            ProjectCache.prune(now: Date() + 6 * Self.day)
            #expect(cache.directory.dirExists)
            ProjectCache.prune(now: Date() + 8 * Self.day)
            #expect(!cache.directory.dirExists)
        }
    }

    @Test
    func pruningHappensAtMostOnceADay() throws {
        try withCaches { directory in
            let cache = ProjectCache(project: directory.appending(path: "App"))
            func expire() throws {
                try makeOutput(in: cache)
                try cache.write(.init(project: "/nonexistent", lastUsed: .distantPast))
            }
            try expire()
            ProjectCache.pruneIfNeeded()
            #expect(!cache.directory.dirExists)
            try expire()
            ProjectCache.pruneIfNeeded()
            #expect(cache.directory.dirExists)
            ProjectCache.pruneIfNeeded(now: Date() + 2 * Self.day)
            #expect(!cache.directory.dirExists)
        }
    }

    @Test(.timeLimit(.minutes(1)), .dependencies { $0.out.write = { _, _, _ in } })
    func modelsUseTheirCacheUntilTheyAreClosed() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        let cache = ProjectCache(project: temporary.url)
        let model = ProjectModel(directory: temporary.url)
        // not a project
        await #expect(throws: (any Error).self) { try await model.snapshot() }
        #expect(cache.info != nil)
        #expect(throws: Console.Error.self) { try cache.clean() }
        await model.close()
        #expect(try cache.clean())
    }

    @Test(.timeLimit(.minutes(1)))
    func cleaningEverythingWaitsForLeases() async throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        try await withDependencies {
            $0.systemDirectories.caches = temporary.url.appending(path: "caches")
        } operation: {
            #expect(try !SharedCache.cleanAll())
            let caches = ["First", "Second"].map { ProjectCache(project: temporary.url.appending(path: $0)) }
            for cache in caches { try makeOutput(in: cache) }
            let lease = try await ProjectCache.lease(project: temporary.url.appending(path: "First"))
            let shared = SharedCache().directory
            let module = shared.appending(path: "Foundation.pcm")
            try Data().write(to: module)

            // nothing is deleted if any project is in use
            #expect(throws: Console.Error.self) { try SharedCache.cleanAll() }
            #expect(caches.allSatisfy { output(in: $0).dirExists })
            #expect(FileManager.default.fileExists(atPath: module.path))
            // but other projects can still be cleaned, which leaves the shared cache alone
            #expect(try caches[1].clean())
            #expect(FileManager.default.fileExists(atPath: module.path))

            lease.release()
            #expect(try SharedCache.cleanAll())
            #expect(!caches[0].directory.dirExists)
            #expect(!shared.dirExists)
            #expect(try !SharedCache.cleanAll())
            // and it still works afterwards
            try await ProjectCache.lease(project: temporary.url.appending(path: "First")).release()
        }
    }

    private func output(in cache: ProjectCache) -> URL {
        cache.directory.appending(path: "DerivedData", directoryHint: .isDirectory)
    }

    private func makeOutput(in cache: ProjectCache) throws {
        try FileManager.default.createDirectory(at: output(in: cache), withIntermediateDirectories: true)
        try Data().write(to: output(in: cache).appending(path: "output.o"))
    }

    /// Runs `body` with its own caches directory, so that pruning doesn't affect other tests.
    private func withCaches(_ body: (URL) throws -> Void) throws {
        let temporary = try TemporaryDirectory(name: "ProjectCache")
        try withDependencies {
            $0.systemDirectories.caches = temporary.url.appending(path: "caches")
        } operation: {
            try body(temporary.url)
        }
    }
}
