import Foundation
import Dependencies
import ConcurrencyExtras

/// A set of environment variables.
package struct ProcessEnvironment: Sendable {
    package var variables: @Sendable () -> [String: String]
    package var update: @Sendable (_ name: String, _ value: String?) -> Void

    package init(
        variables: @escaping @Sendable () -> [String: String],
        update: @escaping @Sendable (_ name: String, _ value: String?) -> Void
    ) {
        self.variables = variables
        self.update = update
    }

    /// Variables stored in memory. Changing them doesn't affect the process's environment.
    package init(variables: [String: String]) {
        let storage = LockIsolated(variables)
        self.init(
            variables: { storage.value },
            update: { name, value in storage.withValue { $0[name] = value } }
        )
    }

    /// The value of the environment variable `name`, if it's set. Setting this to `nil` unsets it.
    package subscript(name: String) -> String? {
        get { variables()[name] }
        nonmutating set { update(name, newValue) }
    }
}

extension ProcessEnvironment {
    /// The environment that the process launched with.
    fileprivate static let launch = ProcessInfo.processInfo.environment

    /// Snapshots the environment that the process launched with.
    ///
    /// Call this at launch, before anything changes the environment. Changes made via
    /// ``DependencyValues/rawProcessEnvironment`` do this themselves.
    package static func captureLaunchEnvironment() {
        _ = launch
    }

    /// The process's actual environment.
    ///
    /// Changes aren't thread-safe (`setenv` isn't), so only make them when nothing else
    /// might be reading the environment.
    package static let live = ProcessEnvironment(
        variables: { ProcessInfo.processInfo.environment },
        update: { name, value in
            // so the snapshot doesn't include our own changes
            captureLaunchEnvironment()
            if let value {
                setenv(name, value, 1)
            } else {
                unsetenv(name)
            }
        }
    )
}

private enum RawProcessEnvironmentKey: DependencyKey {
    static let liveValue = ProcessEnvironment.live

    // Tests must never see (or change) the real environment, lest they find (and modify)
    // the developer's files.
    static var testValue: ProcessEnvironment { ProcessEnvironment(variables: [:]) }
}

private enum RawCommandEnvironmentKey: DependencyKey {
    static var liveValue: ProcessEnvironment { ProcessEnvironment(variables: ProcessEnvironment.launch) }

    static var testValue: ProcessEnvironment { ProcessEnvironment(variables: [:]) }
}

/// The xtool settings in the environment that the current command was invoked with.
package struct XToolConfiguration: Sendable {
    package var raw: ProcessEnvironment

    package init(raw: ProcessEnvironment) {
        self.raw = raw
    }

    /// The value of `key`, if it's set.
    package subscript(key: ConfigurationKey) -> String? {
        raw[key.name]
    }
}

extension DependencyValues {
    /// The process's actual environment.
    ///
    /// We sanitize this environment so SwiftBuild and other subprocesses see a consistent env,
    /// reducing rebuilds. Use this when you need the actual env for interfacing with children.
    ///
    /// To read xtool's configuration vars, you almost always want ``configuration`` instead.
    package var rawProcessEnvironment: ProcessEnvironment {
        get { self[RawProcessEnvironmentKey.self] }
        set { self[RawProcessEnvironmentKey.self] = newValue }
    }

    /// All of the environment variables that the current command was invoked with.
    ///
    /// Normally it's the environment that the process launched with, before xtool changed
    /// anything. When xtool runs as a daemon, this is the client's environment, even on the
    /// server. Use this to pass the whole environment on (e.g. to a server or an emulated tool);
    /// read settings with ``configuration``.
    package var rawCommandEnvironment: ProcessEnvironment {
        get { self[RawCommandEnvironmentKey.self] }
        set { self[RawCommandEnvironmentKey.self] = newValue }
    }

    /// The settings that the current command was invoked with.
    ///
    /// Settings must be declared as a ``ConfigurationKey``, whose `kind` says whether a project
    /// server can change it between commands.
    package var configuration: XToolConfiguration {
        XToolConfiguration(raw: rawCommandEnvironment)
    }
}
