import Foundation
import ConcurrencyExtras
import Testing
import XUtils

struct FileLockTests {
    @Test func excludesConcurrentHolders() async throws {
        let tmp = try TemporaryDirectory(name: "file-lock-exclude")
        let url = tmp.url.appendingPathComponent("nested/state.lock")

        let holders = LockIsolated(0)
        let overlapped = LockIsolated(false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    // Each call opens its own descriptor, as separate processes would.
                    try await withFileLock(at: url) {
                        holders.withValue {
                            $0 += 1
                            if $0 > 1 { overlapped.setValue(true) }
                        }
                        try await Task.sleep(for: .milliseconds(30))
                        holders.withValue { $0 -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(!overlapped.value)
    }

    @Test func notifiesOnceOnContention() async throws {
        let tmp = try TemporaryDirectory(name: "file-lock-contention")
        let url = tmp.url.appendingPathComponent("state.lock")

        let notifications = LockIsolated(0)
        let acquired = LockIsolated(false)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withFileLock(at: url) {
                    acquired.setValue(true)
                    try await Task.sleep(for: .milliseconds(120))
                }
            }
            while !acquired.value {
                try await Task.sleep(for: .milliseconds(5))
            }
            group.addTask {
                try await withFileLock(
                    at: url,
                    contentionDelay: .milliseconds(30),
                    onContention: { notifications.withValue { $0 += 1 } },
                    { /* no-op */ }
                )
            }
            try await group.waitForAll()
        }
        #expect(notifications.value == 1)
    }

    @Test func honorsCancellationWhileWaiting() async throws {
        let tmp = try TemporaryDirectory(name: "file-lock-cancel")
        let url = tmp.url.appendingPathComponent("state.lock")

        let acquired = LockIsolated(false)
        let holder = Task {
            try await withFileLock(at: url) {
                acquired.setValue(true)
                try await Task.sleep(for: .seconds(5))
            }
        }
        defer { holder.cancel() }

        while !acquired.value {
            try await Task.sleep(for: .milliseconds(5))
        }

        let waiter = Task {
            try await withFileLock(at: url) {}
        }
        try await Task.sleep(for: .milliseconds(40))
        waiter.cancel()

        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
    }
}
