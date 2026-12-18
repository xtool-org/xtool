import Dependencies
import Foundation
import Testing
import XUtils

@Suite struct TemporaryDirectoryTests {
    private let caches = FileManager.default.temporaryDirectory
        .appending(path: "TemporaryDirectoryTests-\(UUID().uuidString)")

    private var cacheDirectory: URL {
        withDependencies {
            $0.systemDirectories.caches = caches
        } operation: {
            d.cacheDirectory
        }
    }

    /// Claims a tmpdir root in ``cacheDirectory``, pruning any orphans there.
    private func claimRoot() throws {
        try withDependencies {
            $0.systemDirectories.caches = caches
        } operation: {
            _ = try TemporaryDirectory(name: "Test")
        }
    }

    @Test func prunesUnownedDirectories() throws {
        defer { try? FileManager.default.removeItem(at: caches) }
        let root = cacheDirectory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // a directory whose owner exited
        let exited = root.appending(path: "pid-1-0")
        try FileManager.default.createDirectory(at: exited, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: exited.path + ".lock", contents: nil)

        // a directory without a lock
        let unlocked = root.appending(path: "pid-2-0")
        try FileManager.default.createDirectory(at: unlocked, withIntermediateDirectories: true)

        // a directory whose owner is still running
        let running = root.appending(path: "pid-3-0")
        try FileManager.default.createDirectory(at: running, withIntermediateDirectories: true)
        let lock = try FileDescriptor.open(
            FilePath(running.path + ".lock"), .readWrite, options: [.create, .closeOnExec],
            permissions: .ownerReadWrite
        )
        defer { try? lock.close() }
        #expect(try lock.tryLock(mode: .exclusive))

        try claimRoot()

        #expect(!FileManager.default.fileExists(atPath: exited.path))
        #expect(!FileManager.default.fileExists(atPath: exited.path + ".lock"))
        #expect(!FileManager.default.fileExists(atPath: unlocked.path))
        #expect(running.dirExists)
        #expect(FileManager.default.fileExists(atPath: running.path + ".lock"))
    }

    @Test func childProcessesDoNotInheritTheLock() throws {
        defer { try? FileManager.default.removeItem(at: caches) }
        try claimRoot()

        let pid = ProcessInfo.processInfo.processIdentifier
        let lockPath = cacheDirectory.appending(path: "pid-\(pid)-0.lock").path
        var lockStat = stat()
        try #require(stat(lockPath, &lockStat) == 0)

        let descriptors = (0..<getdtablesize()).filter { fd in
            var fdStat = stat()
            return fstat(fd, &fdStat) == 0 && fdStat.st_dev == lockStat.st_dev && fdStat.st_ino == lockStat.st_ino
        }
        try #require(!descriptors.isEmpty)
        for fd in descriptors {
            #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
        }
    }
}
