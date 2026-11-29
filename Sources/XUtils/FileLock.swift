import Foundation

/// Runs `operation` while holding an exclusive advisory lock on the file at `url`.
///
/// The lock excludes other processes as well as other callers in this process.
/// It waits by polling, so no thread is blocked and cancellation is honored, and
/// the kernel releases it if the process dies.
///
/// If the lock is still held by someone else after `contentionDelay`, `onContention`
/// is called once, so callers can tell the user why they are waiting.
package func withFileLock<T: Sendable>(
    at url: URL,
    contentionDelay: Duration = .seconds(2),
    onContention: (@Sendable () -> Void)? = nil,
    _ operation: @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    let fd = try openLockFile(at: url)
    defer { try? fd.close() }
    if try !fd.tryLock(mode: .exclusive) {
        let deadline = ContinuousClock.now + contentionDelay
        var notified = false
        var delay = Duration.milliseconds(20)
        repeat {
            let now = ContinuousClock.now
            if !notified, now >= deadline {
                notified = true
                onContention?()
            }
            let sleepDuration = if !notified {
                min(delay, max(.zero, deadline - now))
            } else {
                delay
            }
            try await Task.sleep(for: sleepDuration)
            delay = min(delay * 2, .milliseconds(160))
        } while try !fd.tryLock(mode: .exclusive)
    }
    return try await operation()
}

private func openLockFile(at url: URL) throws -> FileDescriptor {
    let path = FilePath(url.path)
    do {
        return try FileDescriptor.open(path, .writeOnly, options: [.create], permissions: [.ownerReadWrite])
    } catch let error as Errno where error == .noSuchFileOrDirectory {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try FileDescriptor.open(path, .writeOnly, options: [.create], permissions: [.ownerReadWrite])
    }
}
