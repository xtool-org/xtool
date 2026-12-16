import XUtils

/// The xtool settings that a project server reads once, for its whole lifetime.
///
/// These are the ``ConfigurationKey``s of kind ``ConfigurationKey/Kind/persistentConfig``. The
/// server reads them from the environment it was started with, which for automatically started
/// servers is that of the client that started them. They're part of the server's identity, so a
/// client with different settings restarts it.
struct PersistentConfiguration: Hashable, Sendable {
    static let names = Set(ConfigurationKey.all.lazy.filter { $0.kind == .persistentConfig }.map(\.name))

    var variables: [String: String]

    init(variables: [String: String]) {
        self.variables = variables
    }

    /// The settings in `environment`, the invoking environment.
    init(invokedWith environment: [String: String]) {
        self.init(variables: environment.filter { Self.names.contains($0.key) })
    }

    /// A digest of the settings, so that identities can be compared without revealing them.
    var digest: String {
        BuildEnvironment.digest(of: variables)
    }
}
