import Foundation

/// Retry budget shared by the nested GrandSlam retry
/// loops of one authentication: init retries inside
/// `GrandSlamClient.send` and whole-exchange restarts
/// after a transient complete failure draw from the
/// same five retries, so the loops cannot multiply
/// each other's attempts and backoff. The
/// re-authentication after 2FA keeps drawing from the
/// budget the login began with instead of resetting
/// it. An actor because the budget crosses suspension
/// points between those loops.
actor GrandSlamRetryBudget {
    private var retriesUsed = 0

    /// Records one retry and returns its 1-based number
    /// for backoff, or nil when the budget is spent.
    func nextRetry() -> Int? {
        guard retriesUsed < 5 else { return nil }
        retriesUsed += 1
        return retriesUsed
    }
}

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
