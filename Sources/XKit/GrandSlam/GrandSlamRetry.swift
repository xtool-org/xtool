import Foundation

/// Retries an operation when Apple's GrandSlam edge answers with a
/// transient 502/503/504 (see xtool#523). Callers must only wrap
/// replay-safe requests: GrandSlamClient checks
/// `GrandSlamRequest.isReplaySafe` so 2FA delivery/verification is
/// never replayed.
enum GrandSlamRetry {
    static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? HTTPResponseError else { return false }
        return [502, 503, 504].contains(error.status.code)
    }

    /// Backoff before retry number `attempt` (1-based).
    static func waitSeconds(attempt: Int) -> Int {
        min(attempt * 3, 15)
    }

    static func run<T>(
        maxAttempts: Int = 6,
        _ operation: sending () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch let error where isTransient(error)
                && attempt < maxAttempts - 1 {
                attempt += 1
                try await Task.sleep(for: .seconds(waitSeconds(attempt: attempt)))
            }
        }
    }
}
