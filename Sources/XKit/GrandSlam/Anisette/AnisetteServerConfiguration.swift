import Foundation

/// Resolves the Omnisette server used for Anisette data.
///
/// The default is xtool's historical server. `XTL_ANISETTE_URL` can point at
/// any omnisette-server v3 deployment, which is useful when the default is
/// unreachable or rejected by Apple.
enum AnisetteServerConfiguration {
    static let environmentVariable = "XTL_ANISETTE_URL"
    static let defaultBaseURL = URL(string: "https://mac-ani.jkcoxson.com")!

    enum ConfigurationError: LocalizedError, Equatable {
        case invalidURL(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL(let value):
                return "\(AnisetteServerConfiguration.environmentVariable) must be an http or "
                    + "https URL with a host, got \"\(value)\"."
            }
        }
    }

    static func baseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        guard let raw = environment[environmentVariable]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else {
            return defaultBaseURL
        }

        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false
        else {
            throw ConfigurationError.invalidURL(raw)
        }
        return url
    }

    /// Used to invalidate provisioning data and saved logins when the server
    /// changes. The default keeps its historical value so existing installs
    /// are not logged out by this change.
    static func providerID(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let legacyID = "mac-omnisette"
        guard let raw = environment[environmentVariable]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else {
            return legacyID
        }
        if let url = try? baseURL(environment: environment), url == defaultBaseURL {
            return legacyID
        }
        return "\(legacyID):\(raw)"
    }
}
