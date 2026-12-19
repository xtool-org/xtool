import Foundation

/// Retries an operation when Apple's GrandSlam edge answers with a
/// transient 502/503/504 (see xtool#523). Those responses are an HTML
/// error page sent before the request is processed, so replaying the
/// request is safe for the idempotent lookup/init/provisioning calls
/// this is used for.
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
        maxAttempts: Int = 10,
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
