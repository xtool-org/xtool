import Crypto
import Dependencies
import Foundation
import XUtils

/// The environment variables that builds run with.
///
/// Builds don't inherit the environment of whoever invoked xtool. Like builds in Xcode.app, and
/// Bazel's strict action environment, they get a minimal, fixed environment instead. Otherwise
/// variables that differ between shells and editors (e.g. a per-shell `PATH` entry) would
/// invalidate the build whenever it's invoked from somewhere else.
///
/// Builds run in the project server, which applies this to its whole process at startup, so that
/// everything it runs (Swift Build, SwiftPM, tools they spawn) sees the same environment. The
/// build environment is part of the server's identity: a client with a different one restarts it.
///
/// To pass a variable to builds, set `XTL_ENV_<NAME>=<value>`, which sets `<NAME>=<value>`.
/// For example, `XTL_ENV_PATH="$PATH"` builds with the current `PATH`.
package struct BuildEnvironment: Hashable, Sendable {
    static let prefix = "XTL_ENV_"

    /// The `PATH` that Xcode.app builds with. Swift Build adds toolchain directories to this.
    static let defaultPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// Variables that are taken from the invoking environment as-is: the ``ConfigurationKey``s of
    /// kind ``ConfigurationKey/Kind/build``.
    static let inheritedNames = Set(ConfigurationKey.all.lazy.filter { $0.kind == .build }.map(\.name))

    package var variables: [String: String]

    package init(variables: [String: String]) {
        self.variables = variables
    }

    /// The build environment derived from `environment`, the invoking environment.
    package init(invokedWith environment: [String: String]) {
        var variables = ["PATH": Self.defaultPath]
        for (name, value) in environment where Self.inheritedNames.contains(name) {
            variables[name] = value
        }
        for (name, value) in environment where name.hasPrefix(Self.prefix) {
            let forwarded = String(name.dropFirst(Self.prefix.count))
            guard !forwarded.isEmpty else { continue }
            variables[forwarded] = value
        }
        self.init(variables: variables)
    }

    /// A digest of the variables, so that identities can be compared without revealing them.
    var digest: String {
        Self.digest(of: variables)
    }

    static func digest(of variables: [String: String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // encoding a [String: String] can't fail
        let data = (try? encoder.encode(variables)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Replaces the process's environment with this one.
    ///
    /// This isn't thread-safe, so call it before anything else might read the environment.
    func apply() {
        @Dependency(\.rawProcessEnvironment) var processEnvironment
        for name in processEnvironment.variables().keys where variables[name] == nil {
            processEnvironment[name] = nil
        }
        for (name, value) in variables {
            processEnvironment[name] = value
        }
    }
}
