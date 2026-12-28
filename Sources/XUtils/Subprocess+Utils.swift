#if canImport(Subprocess)
import Dependencies
import Subprocess
import Foundation

extension ExecutionResult {
    @discardableResult
    public func checkSuccess() throws(SubprocessFailure) -> Self {
        try terminationStatus.checkSuccess()
        return self
    }
}

extension TerminationStatus {
    fileprivate func checkSuccess() throws(SubprocessFailure) {
        if let failure { throw failure }
    }

    private var failure: SubprocessFailure? {
        if isSuccess { return nil }
        switch self {
        case .exited(let code): return .exited(code)
        case .signaled(let code): return .signaled(code)
        }
    }
}

public enum SubprocessFailure: Error {
    case exited(TerminationStatus.Code)
    case signaled(TerminationStatus.Code)
}

extension PlatformOptions {
    public static var withGracefulShutDown: Self {
        .init().withGracefulShutDown
    }

    public var withGracefulShutDown: Self {
        var copy = self
        copy.teardownSequence = [
            .gracefulShutDown(
                allowedDurationToNextStep: .milliseconds(500)
            )
        ]
        return copy
    }
}

/// Provides a subprocess with outputs that write to `d.out`.
///
/// Run a single subprocess in `body`, using each output once. This returns after everything that the
/// subprocess wrote has been written to `d.out`.
@discardableResult
nonisolated(nonsending) public func withXToolOutput<R>(
    _ body: (_ output: FileDescriptorOutput, _ error: FileDescriptorOutput) async throws -> R
) async throws -> R {
    @Dependency(\.out) var out
    let output = try OutputForwarder(to: out, stream: .stdout)
    let error = try OutputForwarder(to: out, stream: .stderr)
    defer {
        await output.finish()
        await error.finish()
    }
    return try await body(
        .fileDescriptor(output.descriptor, closeAfterSpawningProcess: true),
        .fileDescriptor(error.descriptor, closeAfterSpawningProcess: true)
    )
}

extension Executable {
    /// Finds this executable in the `PATH` that the current command was invoked with.
    ///
    /// Use this for tools that the user chooses. The process's own `PATH` might be the one that builds use.
    package func resolveInCommandPath() async throws -> FilePath {
        @Dependency(\.rawCommandEnvironment) var environment
        return try await resolveExecutablePath(in: environment.subprocessEnvironment)
    }
}

extension ProcessEnvironment {
    /// These variables, as the whole environment of a subprocess.
    package var subprocessEnvironment: Environment {
        .custom([]).updating(
            Dictionary(uniqueKeysWithValues: variables().map {
                (Environment.Key(stringLiteral: $0.key), $0.value)
            })
        )
    }
}
#endif
