// swiftlint:disable prefer_dependency_print

import ConcurrencyExtras
import Dependencies
import Foundation
import CXKit

public struct CommandOutput: DependencyKey, Sendable {
    public enum Stream: String, Codable, Sendable {
        case stdout
        case stderr
    }

    public var write: @Sendable (_ data: Data, _ stream: Stream, _ flush: Bool) -> Void

    public init(write: @escaping @Sendable (Data, Stream, Bool) -> Void) {
        self.write = write
    }

    public func print(
        _ message: String = "",
        terminator: String = "\n",
        stream: Stream = .stdout,
        flush: Bool = false
    ) {
        write(Data((message + terminator).utf8), stream, flush)
    }

    @_disfavoredOverload
    public func print(
        _ items: Any...,
        separator: String = " ",
        terminator: String = "\n",
        stream: Stream = .stdout,
        flush: Bool = false
    ) {
        print(
            items.map { String(describing: $0) }.joined(separator: separator),
            terminator: terminator,
            stream: stream,
            flush: flush
        )
    }

    public static var liveValue: Self {
        let outputLock = NSLock()
        return Self { data, stream, flush in
            let descriptor: FileDescriptor = stream == .stdout ? .standardOutput : .standardError
            // Keep concurrent messages together, including across partial writes.
            outputLock.withLock {
                try? data.withUnsafeBytes { try descriptor.writeAllWaiting($0) }
                if flush { fflush(get_stdout()) }
            }
        }
    }

    public static var testValue: Self { Self(write: unimplemented("CommandOutput.write")) }
}

/// Forwards whatever a subprocess writes to a file descriptor to a ``CommandOutput``.
struct OutputForwarder: Sendable {
    private struct Progress {
        var chunks = 0
        var isWriting = false
    }

    /// What the subprocess should write to. Close this after spawning it.
    let descriptor: FileDescriptor
    private let progress = LockIsolated(Progress())
    /// Ends once everything has been forwarded, or we've given up waiting for that.
    private let finished: AsyncStream<Never>
    private let continuation: AsyncStream<Never>.Continuation

    init(to output: CommandOutput, stream: CommandOutput.Stream) throws {
        let (readFD, writeFD) = try FileDescriptor.pipe()
        let input: DispatchInput
        do {
            input = try DispatchInput(fileDesciptor: readFD)
        } catch {
            try? readFD.close()
            try? writeFD.close()
            throw error
        }
        descriptor = writeFD
        (finished, continuation) = AsyncStream.makeStream(of: Never.self)
        Task { [progress, continuation] in
            while let next = try? await input.read() {
                progress.withValue {
                    $0.chunks += 1
                    $0.isWriting = true
                }
                output.write(next, stream, false)
                progress.withValue { $0.isWriting = false }
            }
            continuation.finish()
            await input.close()
            try? readFD.close()
        }
    }

    /// Waits for everything that the subprocess wrote to be forwarded. Call this once it exits.
    ///
    /// Any processes that the subprocess left running could hold the descriptor open indefinitely, so this
    /// stops waiting if nothing has been written for `gracePeriod`. Their output is still forwarded.
    func finish(gracePeriod: Duration = .seconds(2)) async {
        let timeout = Task {
            var previous: Int?
            while true {
                let current = progress.value
                if !current.isWriting, current.chunks == previous { break }
                previous = current.chunks
                try await Task.sleep(for: gracePeriod)
            }
            continuation.finish()
        }
        // an unstructured task, so that we still wait if we've been cancelled
        await Task { for await _ in finished {} }.value
        timeout.cancel()
    }
}

extension DependencyValues {
    public var out: CommandOutput {
        get { self[CommandOutput.self] }
        set { self[CommandOutput.self] = newValue }
    }
}
