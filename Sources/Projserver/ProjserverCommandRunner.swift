import ArgumentParser
import Dependencies
import XCLIUtils

package struct ProjserverCommandRunner: TestDependencyKey, Sendable {
    package var version: CommandVersion
    package var run: @Sendable ([String]) async throws -> Void
    package var describeError: @Sendable (any Error) -> (code: Int32, message: String)

    package init(
        version: CommandVersion,
        run: @escaping @Sendable ([String]) async throws -> Void,
        describeError: @escaping @Sendable (any Error) -> (code: Int32, message: String),
    ) {
        self.version = version
        self.run = run
        self.describeError = describeError
    }

    package static var testValue: Self {
        Self(
            version: .unversioned,
            run: unimplemented(),
            describeError: {
                (
                    code: ProjserverControlCommand.exitCode(for: $0).rawValue,
                    message: ProjserverControlCommand.fullMessage(for: $0),
                )
            }
        )
    }
}

extension DependencyValues {
    package var projserverCommandRunner: ProjserverCommandRunner {
        get { self[ProjserverCommandRunner.self] }
        set { self[ProjserverCommandRunner.self] = newValue }
    }
}
