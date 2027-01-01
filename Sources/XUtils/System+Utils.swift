import Foundation

#if canImport(System)
import System

public typealias FilePath = System.FilePath
public typealias FileDescriptor = System.FileDescriptor
public typealias Errno = System.Errno
#else
import SystemPackage

public typealias FilePath = SystemPackage.FilePath
public typealias FileDescriptor = SystemPackage.FileDescriptor
public typealias Errno = SystemPackage.Errno

extension URL {
    public init?(filePath: FilePath) {
        self.init(filePath: filePath.string)
    }
}

extension FilePath {
    public init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        self.init(url.path)
    }
}
#endif

extension URL {
    /// The URL's path, as a `FilePath`.
    package var filePath: FilePath {
        FilePath(path)
    }
}

extension FileDescriptor {
    /// Writes every byte, waiting for capacity if the descriptor is nonblocking.
    package func writeAllWaiting(_ bytes: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < bytes.count {
            do {
                // Swift System retries EINTR; retain the offset when a write is partial.
                let count = try write(UnsafeRawBufferPointer(rebasing: bytes[offset...]))
                guard count > 0 else { throw Errno.ioError }
                offset += count
            } catch let error as Errno where error == .resourceTemporarilyUnavailable || error == .wouldBlock {
                var descriptor = pollfd(fd: rawValue, events: Int16(POLLOUT), revents: 0)
                while true {
                    try Task.checkCancellation()
                    // periodically wake up to check for cancellation
                    let result = poll(&descriptor, 1, 100)
                    if result > 0 { break }
                    if result == -1 {
                        let error = Errno(rawValue: errno)
                        guard error != .interrupted else { continue }
                        throw error
                    }
                }
                // Retry write to report terminal errors (including POLLERR/POLLNVAL).
            }
        }
    }

    public enum LockMode {
        case shared
        case exclusive

        fileprivate var raw: CInt {
            switch self {
            case .shared: LOCK_SH
            case .exclusive: LOCK_EX
            }
        }
    }

    /// Locks the file at `url`, creating it (and its directory) if needed.
    ///
    /// Returns `nil` if someone else holds a conflicting lock. Whoever has an exclusive lock may delete the
    /// file, so this makes sure that the file it locked is still the one at `url`.
    ///
    /// Release the lock with ``unlockAndClose()``.
    package static func tryLockingFile(at url: URL, mode: LockMode) throws -> FileDescriptor? {
        var retries = 100
        while true {
            let descriptor: FileDescriptor
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                descriptor = try open(
                    FilePath(url.path), .readWrite,
                    options: [.create, .closeOnExec], permissions: [.ownerRead, .ownerWrite]
                )
            } catch where retries > 0 {
                // Someone might be deleting the directory. There are several errors for that, e.g. macOS
                // uses EINVAL while it's in progress.
                retries -= 1
                continue
            }
            do {
                guard try descriptor.tryLock(mode: mode) else {
                    try descriptor.close()
                    return nil
                }
            } catch {
                try? descriptor.close()
                throw error
            }
            if descriptor.isLinked(at: url.path) { return descriptor }
            try descriptor.close()
        }
    }

    /// Closes a locked file, releasing the lock right away.
    ///
    /// Closing it isn't enough: a process that we're in the middle of spawning has a copy of the descriptor
    /// until it calls `exec`, and the lock is held until every copy is closed.
    package func unlockAndClose() throws {
        let result = flock(rawValue, LOCK_UN)
        let error = Errno(rawValue: errno)
        try close()
        if result != 0 { throw error }
    }

    /// Whether this descriptor refers to the file currently at `path`.
    func isLinked(at path: String) -> Bool {
        // unqualified `stat` would refer to FileDescriptor.stat(), which needs a newer OS
        var opened = Foundation::stat()
        var linked = Foundation::stat()
        guard fstat(rawValue, &opened) == 0, Foundation::stat(path, &linked) == 0 else { return false }
        return opened.st_dev == linked.st_dev && opened.st_ino == linked.st_ino
    }

    public func tryLock(mode: LockMode) throws -> Bool {
        if flock(rawValue, mode.raw | LOCK_NB) == 0 {
            return true
        }
        let err = errno
        if err == EWOULDBLOCK {
            return false
        }
        throw Errno(rawValue: err)
    }
}
