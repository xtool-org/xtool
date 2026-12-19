import Foundation

/// Retries an operation when Apple's GrandSlam edge answers with a
/// transient 502/503/504 (see xtool#523). Those responses are an HTML
/// error page sent before the request is processed, so replaying the
/// request is safe for the idempotent lookup/init/provisioning calls
/// this is used for.
enum GrandSlamRetry {
    static func run<T>(
        maxAttempts: Int = 10,
        _ operation: sending () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await operation()
            } catch let error as HTTPResponseError
                where [502, 503, 504].contains(error.status.code)
                    && attempt < maxAttempts - 1 {
                attempt += 1
                let wait = min(attempt * 3, 15)
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }
}
