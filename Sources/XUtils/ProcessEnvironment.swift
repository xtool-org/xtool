import Foundation
import Dependencies

/// The process's environment variables.
package struct ProcessEnvironment: Sendable {
    package var variables: @Sendable () -> [String: String]

    package init(variables: @escaping @Sendable () -> [String: String]) {
        self.variables = variables
    }

    package init(variables: [String: String]) {
        self.init(variables: { variables })
    }

    /// The value of the environment variable `name`, if it's set.
    package subscript(name: String) -> String? {
        variables()[name]
    }
}

extension ProcessEnvironment: DependencyKey {
    package static let liveValue = ProcessEnvironment(variables: { ProcessInfo.processInfo.environment })

    // Tests must never see the real environment, lest they find (and modify)
    // the developer's files.
    package static let testValue = ProcessEnvironment(variables: [:])
}

extension DependencyValues {
    package var processEnvironment: ProcessEnvironment {
        get { self[ProcessEnvironment.self] }
        set { self[ProcessEnvironment.self] = newValue }
    }
}
